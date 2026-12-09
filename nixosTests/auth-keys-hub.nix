{
  pkgs,
  auth-keys-hub,
  nixosModule,
  renderTestCliFlags,
  cacheHeader,
}: let
  upstreamHosts = {
    github.host = "http://github";
    gitlab.host = "http://gitlab";
  };
  cliFlags = pkgs.lib.escapeShellArgs (renderTestCliFlags upstreamHosts []);
  # Shared test fixture; its version is fixed and decoupled from the app.
  mockServer = pkgs.crystal.buildCrystalPackage {
    pname = "mock-server";
    version = "0";
    src = ./.;
    format = "crystal";
    doInstallCheck = false;
    crystalBinaries.mock-server.src = "mock-server.cr";
  };
  mockNode = provider: {
    networking.firewall.allowedTCPPorts = [80];
    systemd.services."mock-${provider}" = {
      wantedBy = ["multi-user.target"];
      after = ["network.target"];
      serviceConfig.ExecStart = "${mockServer}/bin/mock-server 80 ${./mock-responses}";
    };
  };
  stalledValidator = pkgs.writeShellScript "stalled-ssh-keygen" ''
    echo "$$" > /var/lib/auth-keys-hub/validator.pid
    trap "" HUP
    exec ${pkgs.coreutils}/bin/sleep infinity
  '';
in
  pkgs.testers.runNixOSTest {
    name = "auth-keys-hub-integration";

    nodes = {
      github = mockNode "github";
      gitlab = mockNode "gitlab";

      # SSH server with auth-keys-hub
      sshserver = {nodes, ...}: {
        imports = [nixosModule];

        networking.firewall.enable = false;

        # Host aliases for failure-mode mock server routing.
        # These all point to the github mock server; the mock server uses the
        # Host header to determine which failure mode to activate.
        # `break-testteam-github` fails only paths mentioning "testteam", so the
        # team roster 503s while the per-user .keys endpoints keep working.
        networking.extraHosts = ''
          ${nodes.github.networking.primaryIPAddress} fail-once-github rate-limited-github fail-always-github break-bob-github break-testteam-github
        '';

        # Create test token files
        environment.etc = {
          "auth-keys-hub/github-token".text = "ghp_test_token_mock";
          "auth-keys-hub/gitlab-token".text = "glpat_test_token_mock";
        };

        # No `package` override: the module's own default has to resolve here,
        # otherwise a broken default stays invisible behind the test.
        programs.auth-keys-hub = {
          enable = true;

          # Declaring a static key here would let the test users authenticate
          # without auth-keys-hub, which would make several subtests below pass
          # for the wrong reason. auth-keys-hub has to be the only way in, and a
          # test VM has console access, so the acknowledgement is honest.
          breakGlass.acknowledgeLockoutRisk = true;

          ttl = "10s";
          dataDir = "/var/lib/auth-keys-hub";

          github = {
            inherit (upstreamHosts.github) host;
            users = ["alice" "bob"];
            teams = ["testorg/testteam"];
            tokenFile = "/etc/auth-keys-hub/github-token";
          };

          gitlab = {
            inherit (upstreamHosts.gitlab) host;
            users = ["charlie" "expired"];
            groups = ["testgroup"];
            tokenFile = "/etc/auth-keys-hub/gitlab-token";
          };
        };

        # Create test users
        users.users = {
          alice = {
            isNormalUser = true;
            openssh.authorizedKeys.keys = [];
          };
          bob = {
            isNormalUser = true;
            openssh.authorizedKeys.keys = [];
          };
          charlie = {
            isNormalUser = true;
            openssh.authorizedKeys.keys = [];
          };
          dave = {
            isNormalUser = true;
            openssh.authorizedKeys.keys = [];
          };
          expired = {
            isNormalUser = true;
            openssh.authorizedKeys.keys = [];
          };
        };

        services.openssh = {
          enable = true;
          settings.PasswordAuthentication = false;
        };
      };

      # SSH client
      client = {pkgs, ...}: {
        environment.systemPackages = [pkgs.openssh];
        # The VM test driver uses the client console to run commands.
        programs.ssh.extraConfig = "StdinNull yes";

        # Install SSH keys
        environment.etc = {
          "ssh-keys/alice" = {
            source = ./keys/alice;
            mode = "0600";
          };
          "ssh-keys/alice.pub".source = ./keys/alice.pub;
          "ssh-keys/bob" = {
            source = ./keys/bob;
            mode = "0600";
          };
          "ssh-keys/bob.pub".source = ./keys/bob.pub;
          "ssh-keys/charlie" = {
            source = ./keys/charlie;
            mode = "0600";
          };
          "ssh-keys/charlie.pub".source = ./keys/charlie.pub;
          "ssh-keys/dave" = {
            source = ./keys/dave;
            mode = "0600";
          };
          "ssh-keys/dave.pub".source = ./keys/dave.pub;
          "ssh-keys/expired" = {
            source = ./keys/expired;
            mode = "0600";
          };
          "ssh-keys/expired.pub".source = ./keys/expired.pub;
        };
      };
    };

    testScript = ''
      from datetime import timedelta

      start_all()

      cli = ${builtins.toJSON "${pkgs.lib.getExe auth-keys-hub} ${cliFlags}"}
      run_hub = f"sudo -u auth-keys-hub {cli}"

      with subtest("services initialize"):
        github.wait_for_unit("mock-github")
        github.wait_for_open_port(80)
        gitlab.wait_for_unit("mock-gitlab")
        gitlab.wait_for_open_port(80)
        sshserver.wait_for_unit("sshd")
        client.wait_for_open_port(22, "sshserver")

      with subtest("github user auth"):
        # Alice should be able to authenticate using keys from GitHub
        client.succeed(
          "ssh -v -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "
          "-i /etc/ssh-keys/alice alice@sshserver true"
        )

      with subtest("github user bob auth"):
        # Bob should also be able to authenticate
        client.succeed(
          "ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "
          "-i /etc/ssh-keys/bob bob@sshserver true"
        )

      with subtest("github team auth (with token)"):
        # Run auth-keys-hub to generate consolidated authorized_keys file
        sshserver.succeed("sudo -u auth-keys-hub /etc/ssh/auth-keys-hub")
        # Team members (alice and bob) should be in the authorized_keys
        sshserver.succeed("grep -q ' alice$' /var/lib/auth-keys-hub/authorized_keys")
        sshserver.succeed("grep -q ' bob$' /var/lib/auth-keys-hub/authorized_keys")
        # carol is only a team member, so her key proves the team was resolved
        # through the /api/v3 endpoint the mock insists on
        sshserver.succeed("grep -q ' carol$' /var/lib/auth-keys-hub/authorized_keys")

      with subtest("gitlab user auth"):
        # Charlie should be able to authenticate using keys from GitLab
        client.succeed(
          "ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "
          "-i /etc/ssh-keys/charlie charlie@sshserver true"
        )

      with subtest("gitlab group-only user dave authenticates"):
        client.succeed(
          "ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "
          "-i /etc/ssh-keys/dave dave@sshserver true"
        )

      with subtest("gitlab group auth (with token)"):
        sshserver.succeed("sudo -u auth-keys-hub /etc/ssh/auth-keys-hub --force")
        # Dave is available only through the roster.
        sshserver.succeed("grep -q ' dave$' /var/lib/auth-keys-hub/authorized_keys")

      with subtest("expired gitlab keys filtered"):
        # User with expired key should NOT be able to authenticate
        # First verify the expired key is NOT in authorized_keys
        sshserver.fail("grep -q ' expired$' /var/lib/auth-keys-hub/authorized_keys")

        # Try to authenticate - should fail
        client.fail(
          "timeout 10 ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "
          "-i /etc/ssh-keys/expired expired@sshserver true"
        )

      with subtest("sshd distinguishes an empty cache from no readable cache"):
        cache = "/var/lib/auth-keys-hub/authorized_keys_expired"
        marker = "/var/lib/auth-keys-hub/.authorized_keys_expired.failed"
        sshserver.succeed(
          f"{run_hub} "
          "--gitlab-users expired --user expired --force"
        )
        sshserver.succeed(f"cmp {cache} ${cacheHeader}")
        attempt = (
          "ssh -o BatchMode=yes -o IdentitiesOnly=yes -o StrictHostKeyChecking=no "
          "-o UserKnownHostsFile=/dev/null -i /etc/ssh-keys/expired expired@sshserver true"
        )
        command_failed = (
          "journalctl -u sshd --no-pager -o cat | "
          "grep -E 'AuthorizedKeysCommand .*expired.*failed, status 1'"
        )
        client.fail(attempt)
        sshserver.fail(command_failed)

        sshserver.succeed(f"chmod 000 {cache} && sudo -u auth-keys-hub touch {marker}")
        client.fail(attempt)
        sshserver.wait_until_succeeds(command_failed)

        fallback = "test-fallback-key"
        output = sshserver.succeed(
          f"{run_hub} "
          f"--user expired --fallback {fallback}"
        )
        assert output == fallback + "\n", repr(output)
        sshserver.succeed(f"rm {cache} {marker}")

      with subtest("cache survives API outage"):
        github.succeed("systemctl stop mock-github.service")
        gitlab.succeed("systemctl stop mock-gitlab.service")

        # Authentication should still work with cached keys
        client.succeed(
          "timeout 20s ssh -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "
          "-i /etc/ssh-keys/alice alice@sshserver true"
        )

      with subtest("TTL expiration and recovery"):
        github.succeed("systemctl start mock-github.service")
        gitlab.succeed("systemctl start mock-gitlab.service")
        github.wait_for_open_port(80)
        gitlab.wait_for_open_port(80)

        sshserver.succeed("rm -f /var/lib/auth-keys-hub/.authorized_keys_alice.failed")
        sshserver.succeed("touch -d '1 minute ago' /var/lib/auth-keys-hub/authorized_keys_alice")
        sshserver.succeed("truncate -s 0 /var/lib/auth-keys-hub/log")
        client.succeed(
          "timeout 20s ssh -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "
          "-i /etc/ssh-keys/alice alice@sshserver true"
        )
        sshserver.succeed("grep -q 'Refreshing .*authorized_keys_alice for ' /var/lib/auth-keys-hub/log")

      with subtest("cache files per login name"):
        # Clear the cache for each login name and keep the consolidated cache.
        sshserver.succeed("rm -f /var/lib/auth-keys-hub/authorized_keys_*")

        # All configured keys can authenticate as login name alice.
        sshserver.succeed("sudo -u auth-keys-hub /etc/ssh/auth-keys-hub --user alice")
        # Verify alice-specific cache file exists
        sshserver.succeed("test -f /var/lib/auth-keys-hub/authorized_keys_alice")
        # Verify alice's keys are in alice's cache file
        sshserver.succeed("grep -q ' alice$' /var/lib/auth-keys-hub/authorized_keys_alice")
        # Without constraints, bob's keys should also be in alice's cache file
        sshserver.succeed("grep -q ' bob$' /var/lib/auth-keys-hub/authorized_keys_alice")

        # Call auth-keys-hub for bob
        sshserver.succeed("sudo -u auth-keys-hub /etc/ssh/auth-keys-hub --user bob")
        # Verify bob-specific cache file exists
        sshserver.succeed("test -f /var/lib/auth-keys-hub/authorized_keys_bob")
        # Verify bob's keys are in bob's cache file
        sshserver.succeed("grep -q ' bob$' /var/lib/auth-keys-hub/authorized_keys_bob")
        # Without constraints, alice's keys should also be in bob's cache file
        sshserver.succeed("grep -q ' alice$' /var/lib/auth-keys-hub/authorized_keys_bob")

        # Verify the original consolidated file still exists from previous tests
        sshserver.succeed("test -f /var/lib/auth-keys-hub/authorized_keys")

      with subtest("cache files with login name restrictions"):
        # Only keys allowed for a login name belong in its cache.
        sshserver.succeed("rm -f /var/lib/auth-keys-hub/authorized_keys_*")

        # The entry alice:constrained matches the requested login name.
        sshserver.succeed(f"{run_hub} --github-users alice:constrained,bob:otherlimit --user constrained --force")
        # Verify constrained-specific cache file exists
        sshserver.succeed("test -f /var/lib/auth-keys-hub/authorized_keys_constrained")
        # Verify alice's keys are in the constrained cache file (alice:constrained matches)
        sshserver.succeed("grep -q ' alice$' /var/lib/auth-keys-hub/authorized_keys_constrained")
        # Verify bob's keys are NOT in the constrained cache file (bob:otherlimit doesn't match)
        sshserver.fail("grep -q ' bob$' /var/lib/auth-keys-hub/authorized_keys_constrained")

      with subtest("retry on transient 5xx"):
        sshserver.succeed("truncate -s 0 /var/lib/auth-keys-hub/log")
        sshserver.fail("test -e /var/lib/auth-keys-hub/authorized_keys_retry-5xx")
        sshserver.succeed(f"{run_hub} --github-users alice --github-host http://fail-once-github --user retry-5xx --max-attempts 2 --force")
        sshserver.succeed("grep -q ' alice$' /var/lib/auth-keys-hub/authorized_keys_retry-5xx")
        sshserver.succeed("grep -q 'Server error 503' /var/lib/auth-keys-hub/log")
        sshserver.fail("test -e /var/lib/auth-keys-hub/.authorized_keys_retry-5xx.failed")

      with subtest("rate limit 429 falls back to cache"):
        # Pre-populate cache with a successful fetch
        sshserver.succeed(f"{run_hub} --github-users alice --user ratelimit-test --force")
        sshserver.succeed("grep -q ' alice$' /var/lib/auth-keys-hub/authorized_keys_ratelimit-test")

        sshserver.succeed("truncate -s 0 /var/lib/auth-keys-hub/log")

        # Fetch via rate-limited host -- always returns 429
        sshserver.succeed(f"{run_hub} --github-users alice --github-host http://rate-limited-github --user ratelimit-test --ttl 0s")
        # Cached keys should still be served (not overwritten with empty)
        sshserver.succeed("grep -q ' alice$' /var/lib/auth-keys-hub/authorized_keys_ratelimit-test")
        sshserver.succeed("grep -q 'Rate limited' /var/lib/auth-keys-hub/log")

      with subtest("all retries exhausted falls back to cache"):
        # Pre-populate cache with a successful fetch
        sshserver.succeed(f"{run_hub} --github-users alice --user exhaust-test --force")
        sshserver.succeed("grep -q ' alice$' /var/lib/auth-keys-hub/authorized_keys_exhaust-test")

        sshserver.succeed("truncate -s 0 /var/lib/auth-keys-hub/log")

        # Fetch via fail-always host -- always returns 503, all retries should fail
        sshserver.succeed(f"{run_hub} --github-users alice --github-host http://fail-always-github --user exhaust-test --max-attempts 2 --ttl 0s")
        # Cached keys should still be served after retry exhaustion
        sshserver.succeed("grep -q ' alice$' /var/lib/auth-keys-hub/authorized_keys_exhaust-test")
        sshserver.succeed("grep -q 'All 2 attempts exhausted' /var/lib/auth-keys-hub/log")

      with subtest("partial failure keeps cached keys"):
        # Pre-populate cache with both users
        sshserver.succeed(f"{run_hub} --github-users alice,bob --user partial-test --force")
        sshserver.succeed("grep -q ' alice$' /var/lib/auth-keys-hub/authorized_keys_partial-test")
        sshserver.succeed("grep -q ' bob$' /var/lib/auth-keys-hub/authorized_keys_partial-test")

        sshserver.succeed("truncate -s 0 /var/lib/auth-keys-hub/log")

        # Only bob's request fails now; alice still resolves. The cache must be
        # kept intact instead of being shrunk to alice's keys alone.
        sshserver.succeed(f"{run_hub} --github-users alice,bob --github-host http://break-bob-github --user partial-test --force")
        sshserver.succeed("grep -q ' alice$' /var/lib/auth-keys-hub/authorized_keys_partial-test")
        sshserver.succeed("grep -q ' bob$' /var/lib/auth-keys-hub/authorized_keys_partial-test")
        sshserver.succeed("grep -q 'keeping cached' /var/lib/auth-keys-hub/log")

      with subtest("roster failure keeps cached keys"):
        # An incomplete refresh preserves Carol's key, which comes only from the roster.
        base = (
          f"{run_hub} "
          "--github-users alice --github-teams testorg/testteam "
          "--github-token-file /etc/auth-keys-hub/github-token "
          "--user roster-test --force"
        )
        sshserver.succeed(f"{base} --github-host http://github")
        sshserver.succeed("grep -q ' alice$' /var/lib/auth-keys-hub/authorized_keys_roster-test")
        sshserver.succeed("grep -q ' carol$' /var/lib/auth-keys-hub/authorized_keys_roster-test")

        sshserver.succeed("truncate -s 0 /var/lib/auth-keys-hub/log")

        sshserver.succeed(f"{base} --github-host http://break-testteam-github")
        sshserver.succeed("grep -q ' alice$' /var/lib/auth-keys-hub/authorized_keys_roster-test")
        sshserver.succeed("grep -q ' carol$' /var/lib/auth-keys-hub/authorized_keys_roster-test")
        sshserver.succeed("grep -q 'refresh incomplete' /var/lib/auth-keys-hub/log")
        sshserver.succeed("grep -q 'keeping cached' /var/lib/auth-keys-hub/log")

      with subtest("roster failure does not delete the cache when only teams are configured"):
        base = (
          f"{run_hub} "
          "--github-teams testorg/testteam "
          "--github-token-file /etc/auth-keys-hub/github-token "
          "--user roster-only --force"
        )
        sshserver.succeed(f"{base} --github-host http://github")
        sshserver.succeed("grep -q ' carol$' /var/lib/auth-keys-hub/authorized_keys_roster-only")

        sshserver.succeed("truncate -s 0 /var/lib/auth-keys-hub/log")

        sshserver.succeed(f"{base} --github-host http://break-testteam-github")
        sshserver.succeed("test -f /var/lib/auth-keys-hub/authorized_keys_roster-only")
        sshserver.succeed("grep -q ' carol$' /var/lib/auth-keys-hub/authorized_keys_roster-only")
        sshserver.succeed("grep -q 'refresh incomplete' /var/lib/auth-keys-hub/log")

      with subtest("unreadable token file keeps the cache and says so in the log"):
        base = (
          f"{run_hub} "
          "--github-host http://github "
          "--github-users alice --github-teams testorg/testteam "
          "--user token-test"
        )
        sshserver.succeed(f"{base} --github-token-file /etc/auth-keys-hub/github-token --force")
        sshserver.succeed("grep -q ' alice$' /var/lib/auth-keys-hub/authorized_keys_token-test")
        sshserver.succeed("grep -q ' carol$' /var/lib/auth-keys-hub/authorized_keys_token-test")

        sshserver.succeed("truncate -s 0 /var/lib/auth-keys-hub/log")

        # The path a sops-nix or agenix secret would occupy before it is
        # provisioned, which is the trigger this guards against.
        missing = "/run/secrets/auth-keys-hub/github-token"

        sshserver.succeed(f"{base} --github-token-file {missing} --ttl 0s")
        sshserver.succeed("grep -q ' alice$' /var/lib/auth-keys-hub/authorized_keys_token-test")
        sshserver.succeed("grep -q ' carol$' /var/lib/auth-keys-hub/authorized_keys_token-test")
        sshserver.succeed("grep -q 'refresh incomplete' /var/lib/auth-keys-hub/log")
        sshserver.succeed("grep -q 'keeping cached' /var/lib/auth-keys-hub/log")
        # The failure has to be remembered, or every connection retries it
        sshserver.succeed("test -f /var/lib/auth-keys-hub/.authorized_keys_token-test.failed")

        # Check the token error itself reached the file log.
        sshserver.succeed(f"grep -q 'reading file {missing}' /var/lib/auth-keys-hub/log")

      with subtest("a token this login never needed does not fail its refresh"):
        # The roster applies to deploy, so constrained-token needs no token.
        sshserver.succeed(
          f"{run_hub} "
          "--github-host http://github "
          "--github-users alice --github-teams testorg/testteam:deploy "
          "--github-token-file /run/secrets/auth-keys-hub/github-token "
          "--user constrained-token --force"
        )
        sshserver.succeed("grep -q ' alice$' /var/lib/auth-keys-hub/authorized_keys_constrained-token")
        sshserver.fail("test -f /var/lib/auth-keys-hub/.authorized_keys_constrained-token.failed")

      with subtest("log file is rotated at the size limit"):
        sshserver.succeed("rm -f /var/lib/auth-keys-hub/log.1")
        # Grow the log past the limit used below
        sshserver.succeed("sudo -u auth-keys-hub sh -c 'yes auth-keys-hub-log-filler | head -c 4096 >> /var/lib/auth-keys-hub/log'")

        sshserver.succeed(f"{run_hub} --github-users alice --user rotate-test --log-max-bytes 2048 --force")

        # The old contents moved aside and the fresh log starts small
        sshserver.succeed("grep -q 'auth-keys-hub-log-filler' /var/lib/auth-keys-hub/log.1")
        sshserver.fail("grep -q 'auth-keys-hub-log-filler' /var/lib/auth-keys-hub/log")
        sshserver.succeed("test $(stat -c %s /var/lib/auth-keys-hub/log) -lt 2048")

      with subtest("invalid login name is rejected"):
        sshserver.succeed("ls -A1 /var/lib/auth-keys-hub > /tmp/akh-files-before")
        sshserver.fail(f"{run_hub} --github-users alice --user ../escape 2>/tmp/akh-invalid-login")
        rejected = "grep -F -- '--user expects a login name' "
        sshserver.succeed(rejected + "/tmp/akh-invalid-login")
        sshserver.succeed(rejected + "/var/lib/auth-keys-hub/log")
        sshserver.succeed("ls -A1 /var/lib/auth-keys-hub | diff -u /tmp/akh-files-before -")

      with subtest("the cache owner must be root or the command user"):
        cache = "/var/lib/auth-keys-hub/authorized_keys_owner-check"
        command = f"{run_hub} --user owner-check --timeout 0s --fallback owner-fallback"
        sshserver.succeed(f"{{ cat ${cacheHeader}; printf 'cached-key\\n'; }} > {cache} && chmod 0644 {cache}")
        keys = sshserver.succeed(command)
        assert keys.strip() == "cached-key", keys

        sshserver.succeed(f"chown nobody {cache}")
        keys = sshserver.succeed(command)
        assert keys.strip() == "owner-fallback", keys

      with subtest("production cache write syncs the file before rename and the directory after"):
        trace = "/tmp/akh-cache-write.trace"
        tracing = "${pkgs.lib.getExe pkgs.strace} -f -y -e trace=fsync,rename,renameat,renameat2"
        sshserver.succeed(f"sudo -u auth-keys-hub {tracing} -o {trace} {cli} --user write-test --force")
        sshserver.succeed(
          "awk '/fsync\\(.*\\.authorized_keys_write-test\\.tmp>.*= 0/ {temp = NR} "
          "/rename.*\\.authorized_keys_write-test\\.tmp.*authorized_keys_write-test.*= 0/ {published = NR} "
          "/fsync\\(.*<\\/var\\/lib\\/auth-keys-hub>.*= 0/ {directory = NR} "
          f"END {{exit !(temp && temp < published && published < directory)}}' {trace}"
        )

      with subtest("refresh deadline kills the stalled OpenSSH validator"):
        data = "/var/lib/auth-keys-hub"
        command = (
          "${pkgs.util-linux}/bin/setpriv --reuid=auth-keys-hub --regid=auth-keys-hub --init-groups "
          f"{cli} --github-users alice --user validator-deadline "
          "--timeout 1s --max-attempts 2 --fallback validator-fallback "
          "--ssh-keygen ${stalledValidator}"
        )
        keys = sshserver.succeed(f"timeout 4s {command}")
        validator_pid = int(sshserver.succeed(f"cat {data}/validator.pid"))
        try:
          sshserver.wait_until_succeeds(f"! kill -0 {validator_pid} 2>/dev/null", timeout=timedelta(seconds=3))
        finally:
          sshserver.execute(f"kill -KILL {validator_pid} 2>/dev/null")
        assert keys.strip() == "validator-fallback", keys
        sshserver.succeed(f"test -f {data}/.authorized_keys_validator-deadline.failed")
        sshserver.succeed(
          f'for input in {data}/.upstream-key* {data}/.authorized_keys_validator-deadline.upstream-key.*; '
          'do test ! -e "$input" || exit 1; done'
        )

      with subtest("concurrent invocations share one refresh"):
        sshserver.succeed("truncate -s 0 /var/lib/auth-keys-hub/log")
        refresh_lines = "grep -c 'Refreshing .*authorized_keys_concurrent for ' /var/lib/auth-keys-hub/log"
        command = f"{cli} --github-users alice,bob --user concurrent --debug"
        github.succeed("systemctl kill --signal=STOP mock-github.service")
        try:
          sshserver.succeed(
            "systemd-run --unit=concurrent-refresh --no-block --uid=auth-keys-hub "
            "--property=Type=oneshot --remain-after-exit sh -c '"
            f"{command} & first=$!; {command} & second=$!; "
            'wait "$first"; first_status=$?; wait "$second" && test "$first_status" -eq 0'
            "'"
          )
          sshserver.wait_until_succeeds(
            "grep -q 'Waiting for refresh lock .*authorized_keys_concurrent' /var/lib/auth-keys-hub/log "
            f"|| test $({refresh_lines}) -eq 2",
            timeout=10,
          )
        finally:
          github.succeed("systemctl kill --signal=CONT mock-github.service")
        sshserver.wait_for_unit("concurrent-refresh.service")

        sshserver.succeed(f"test $({refresh_lines}) -eq 1")
        cache = "/var/lib/auth-keys-hub/authorized_keys_concurrent"
        sshserver.succeed(f"grep -q ' alice$' {cache} && grep -q ' bob$' {cache}")
        sshserver.succeed(f"test $(tail -n +2 {cache} | wc -l) -eq 2")
        sshserver.succeed("test ! -e /var/lib/auth-keys-hub/.authorized_keys_concurrent.tmp")
    '';
  }
