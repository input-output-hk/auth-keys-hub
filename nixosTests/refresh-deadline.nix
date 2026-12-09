{
  pkgs,
  auth-keys-hub,
  requiredCliArgs,
  runCacheCheck,
  cacheHeader,
}: let
  stalls = pkgs.writeText "stall-refresh.c" ''
    #include <netdb.h>
    #include <unistd.h>

    int getaddrinfo(const char *name, const char *service,
                    const struct addrinfo *hints, struct addrinfo **result) {
        static const char message[] = "getaddrinfo entered the resolver stall\n";
        if (write(STDERR_FILENO, message, sizeof(message) - 1) < 0) return EAI_SYSTEM;
        for (;;) pause();
    }

    int fsync(int fd) {
        static const char message[] = "fsync entered the cache write stall\n";
        if (write(STDERR_FILENO, message, sizeof(message) - 1) < 0) return -1;
        for (;;) pause();
    }
  '';
in
  runCacheCheck "auth-keys-hub-refresh-deadline" {
    nativeBuildInputs = [pkgs.stdenv.cc pkgs.util-linux];
  } ''
    cc -shared -fPIC -o "$PWD/stall-refresh.so" ${stalls}
    upstream=(--github-host http://resolver-probe.invalid --github-users alice)

    invoke() {
      local scenario=$1 budget=$2 preload=$3
      shift 3
      timeout --kill-after=1s 3s env LD_PRELOAD="$preload" ${pkgs.lib.getExe auth-keys-hub} \
        ${requiredCliArgs} --dir "$PWD/$scenario" --timeout "$budget" --max-attempts 2 --retry-cooldown 10s \
        --fallback test-fallback --debug "$@"
    }

    check() {
      local scenario=$1 status=0
      shift
      invoke "$scenario" 1s "$@" > "$scenario/stdout" 2> "$scenario/stderr" || status=$?
      if [ "$status" -ne 0 ] || [ "$(cat "$scenario/stdout")" != test-fallback ] ||
        ! grep -Fq 'Refresh deadline exceeded after 2s' "$scenario/stderr"; then
        echo "$scenario: expected fallback and a 2s deadline, got exit $status" >&2
        cat "$scenario/stdout" "$scenario/stderr" >&2
        return 1
      fi
      echo "$scenario: fallback served at the 2s deadline"
    }

    mkdir held-lock stalled-upstream stalled-fsync
    failed=0
    (
      flock -x 9 && check held-lock ""
    ) 9> held-lock/.authorized_keys.lock || failed=1
    grep -F 'Waiting for refresh lock' held-lock/stderr
    test ! -e held-lock/.authorized_keys.failed

    check stalled-upstream "$PWD/stall-refresh.so" "''${upstream[@]}" || failed=1
    grep -Fx 'getaddrinfo entered the resolver stall' stalled-upstream/stderr
    if ! test -f stalled-upstream/.authorized_keys.failed; then
      echo 'stalled-upstream: lock holder did not record an incomplete refresh' >&2
      exit 1
    fi
    grep -F 'refresh incomplete: ' stalled-upstream/log

    invoke stalled-upstream 1s "$PWD/stall-refresh.so" "''${upstream[@]}" > retry.stdout 2> retry.stderr
    grep -Fx 'test-fallback' retry.stdout
    grep -F 'ago, serving cache' retry.stderr
    if grep -F 'getaddrinfo entered the resolver stall' retry.stderr; then
      echo 'stalled-upstream: retry reached the resolver during cooldown' >&2
      exit 1
    fi

    check stalled-fsync "$PWD/stall-refresh.so" || failed=1
    grep -Fx 'fsync entered the cache write stall' stalled-fsync/stderr
    test -f stalled-fsync/.authorized_keys.failed
    test ! -e stalled-fsync/authorized_keys
    test "$failed" -eq 0

    mkdir stalled-log
    { cat ${cacheHeader}; printf 'cached key\n'; } > stalled-log/authorized_keys
    touch -d '2 hours ago' stalled-log/authorized_keys
    mkfifo stalled-log/log
    (
      exec 9<> stalled-log/log
      if LC_ALL=C dd if=/dev/zero of=stalled-log/log oflag=nonblock bs=4096 count=1024 2> fill.stderr; then
        echo 'stalled-log: expected the log pipe to fill' >&2
        exit 1
      fi
      grep -F 'Resource temporarily unavailable' fill.stderr
      status=0
      invoke stalled-log 0s "" > zero-budget.stdout 2> zero-budget.stderr || status=$?
      if [ "$status" -ne 0 ] || [ "$(cat zero-budget.stdout)" != 'cached key' ] ||
        grep -Fq 'Refresh deadline exceeded' zero-budget.stderr; then
        echo "zero-budget: expected the readable cache, got exit $status" >&2
        cat zero-budget.stdout zero-budget.stderr >&2
        exit 1
      fi
      echo 'zero-budget: cache served with a full log pipe'

      status=0
      invoke stalled-log 1s "$PWD/stall-refresh.so" "''${upstream[@]}" > stalled-log/stdout 2> stalled-log/stderr || status=$?
      if [ "$status" -ne 0 ] || [ "$(cat stalled-log/stdout)" != 'cached key' ]; then
        echo "stalled-log: expected the readable cache within budget, got exit $status" >&2
        cat stalled-log/stdout stalled-log/stderr >&2
        exit 1
      fi
      grep -F 'Refreshing ' stalled-log/stderr
      grep -F 'Refresh deadline exceeded after 2s' stalled-log/stderr
      grep -F 'refresh incomplete: ' stalled-log/stderr
      test -f stalled-log/.authorized_keys.failed
      echo 'stalled-log: cache served at the 2s deadline'

      rm stalled-log/authorized_keys
      fdinfo=/proc/$BASHPID/fdinfo/9
      before=$(awk '/^flags:/ {print $2}' "$fdinfo")
      invoke stalled-log 0s "" > full-diagnostics.stdout 2>&9
      after=$(awk '/^flags:/ {print $2}' "$fdinfo")
      grep -Fx 'test-fallback' full-diagnostics.stdout
      if [ -z "$before" ] || [ "$before" != "$after" ]; then
        echo "full-diagnostics: stderr descriptor flags changed from $before to $after" >&2
        exit 1
      fi
      echo "full-diagnostics: stderr descriptor flags stayed at $after"
      { cat ${cacheHeader}; printf 'cached key\n'; } > stalled-log/authorized_keys
      touch -d '2 hours ago' stalled-log/authorized_keys
    )
    rm stalled-log/.authorized_keys.failed
    invoke stalled-log 1s "$PWD/stall-refresh.so" "''${upstream[@]}" > no-reader.stdout 2> no-reader.stderr
    grep -Fx 'cached key' no-reader.stdout
    grep -F 'logging to stderr only' no-reader.stderr
  ''
