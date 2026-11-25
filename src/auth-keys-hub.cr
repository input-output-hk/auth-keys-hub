require "option_parser"
require "./auth-keys-hub/core"

# Injected at build time from the flake's single version source.
# Falls back to "dev" for local/spec builds where the env var is unset.
VERSION = {{ env("AUTH_KEYS_HUB_VERSION") || "dev" }}

# Ensure no errors go to stdout.
# When wrapped by a custom script in sshd's `AuthorizedKeysCommand`,
# the user must be able to suppress all log messages by redirecting stderr.
log_level = Log::Severity::Info

def required_flag(flag, value)
  value || raise ArgumentError.new("missing required flag #{flag}")
end

def positive_integer(flag, value, limit : Int) : Int64
  number = value.to_i64?
  return number if number && number > 0 && number <= limit

  raise ArgumentError.new("#{flag} expects a positive integer no greater than #{limit}, got #{value.inspect}")
end

github_host = "github.com"
gitlab_host = "gitlab.com"
ttl = 1.hour
retry_cooldown = 1.minute
timeout = 5.seconds
max_attempts = 2
log_max_bytes = 1_048_576_i64

github_teams = [] of String
github_users = [] of String
github_token_file : String? = nil
gitlab_groups = [] of String
gitlab_users = [] of String
gitlab_token_file : String? = nil
dir : Path? = nil
ssh_keygen : String? = nil
fallback_key : String? = nil
login_name : String? = nil
force = false

begin
  OptionParser.parse do |parser|
    parser.banner = "Usage: auth-keys-hub [arguments]"

    parser.on("--github-host=HOST", "GitHub Host (e.g. github.com)") { |value| github_host = value }
    parser.on("--github-teams=TEAMS", "GitHub team names, including organization name, comma separated (e.g. acme/ops) ") { |value| github_teams = value.split(",") }
    parser.on("--github-token-file=PATH", "File containing the GitHub token") { |value| github_token_file = value }
    parser.on("--github-users=NAMES", "GitHub user names, comma separated") { |value| github_users = value.split(",") }

    parser.on("--gitlab-groups=GROUPS", "GitLab group paths, including nested groups, comma separated") { |value| gitlab_groups = value.split(",") }
    parser.on("--gitlab-host=HOST", "GitLab Host (e.g. gitlab.com)") { |value| gitlab_host = value }
    parser.on("--gitlab-token-file=PATH", "File containing the GitLab token") { |value| gitlab_token_file = value }
    parser.on("--gitlab-users=NAMES", "GitLab user names, comma separated") { |value| gitlab_users = value.split(",") }

    parser.on("--dir=PATH", "Directory for storing cache and log files") { |value| dir = Path.new(value) }
    parser.on("--ssh-keygen=PATH", "Absolute path to OpenSSH ssh-keygen") { |value| ssh_keygen = value }
    parser.on("--fallback=KEY", "Key served when no cache is readable") { |value|
      abort "ERROR: --fallback expects a non-empty key, got #{value.inspect}" if value.empty?
      fallback_key = value
    }
    parser.on("--ttl=TIMESPAN", "Interval before refresh (e.g. 1d2h3m4s)") { |value| ttl = AuthKeysHub.parse_time_span(value) }
    parser.on("--retry-cooldown=TIMESPAN", "Wait this long before retrying after an incomplete refresh (e.g. 1m)") { |value| retry_cooldown = AuthKeysHub.parse_time_span(value) }
    parser.on("--timeout=TIMESPAN", "HTTP socket timeout (e.g. 5s, 10s)") { |value| timeout = AuthKeysHub.parse_time_span(value) }
    parser.on("--max-attempts=COUNT", "HTTP request attempts before giving up") { |value| max_attempts = positive_integer("--max-attempts", value, Int32::MAX).to_i32 }
    parser.on("--log-max-bytes=BYTES", "Rotate the log file once it reaches this size") { |value| log_max_bytes = positive_integer("--log-max-bytes", value, Int64::MAX) }
    parser.on("--user=LOGINNAME", "Login name requested by sshd") { |value| login_name = value }

    parser.on("--version", "Show only version information") { puts "auth-keys-hub #{VERSION}"; exit }
    parser.on("--force", "Refresh even when the cache is still within its TTL") { force = true }
    parser.on("--debug", "Some logging useful for debugging") { log_level = Log::Severity::Debug }
    parser.on("-h", "--help", "Show this help") { puts parser; exit }

    parser.invalid_option do |flag|
      STDERR.puts "ERROR: #{flag} is not a valid option."
      STDERR.puts parser
      exit 1
    end
  end

  akh = AuthKeysHub.new(
    dir: required_flag("--dir", dir),
    ssh_keygen: required_flag("--ssh-keygen", ssh_keygen),
    github_host: github_host,
    gitlab_host: gitlab_host,
    ttl: ttl,
    retry_cooldown: retry_cooldown,
    timeout: timeout,
    max_attempts: max_attempts,
    log_max_bytes: log_max_bytes,
  )
rescue ex : ArgumentError | OverflowError | OptionParser::Exception
  abort "ERROR: #{ex.message}"
end

akh.github_teams = github_teams
akh.github_users = github_users
akh.github_token_file = github_token_file
akh.gitlab_groups = gitlab_groups
akh.gitlab_users = gitlab_users
akh.gitlab_token_file = gitlab_token_file
akh.fallback_key = fallback_key
akh.force = force

Log.setup_from_env(default_level: log_level, backend: Log::IOBackend.new(io: STDERR))
directory_ready = begin
  akh.prepare_directory
  true
rescue ex
  Log.error { "Could not prepare cache directory #{akh.dir}: #{ex.message}" }
  false
end
log = akh.open_log_file if directory_ready
Log.setup_from_env(
  default_level: log_level,
  backend: Log::IOBackend.new(
    io: log ? IO::MultiWriter.new(STDERR, log) : STDERR,
    dispatcher: Log::DispatchMode::Sync,
  ),
)

begin
  akh.login_name = login_name
  if directory_ready
    begin
      akh.refresh
    rescue ex
      Log.error(exception: ex) { "Could not refresh #{akh.file}" }
    end
  end
  served = akh.output
rescue ex : ArgumentError
  Log.error { ex.message }
  served = false
end
exit 1 unless served
