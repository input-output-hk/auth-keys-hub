require "option_parser"
require "./auth-keys-hub/core"

# Injected at build time from the flake's single version source.
# Falls back to "dev" for local/spec builds where the env var is unset.
VERSION = {{ env("AUTH_KEYS_HUB_VERSION") || "dev" }}

# Ensure no errors go to stdout.
# When wrapped by a custom script in sshd's `AuthorizedKeysCommand`,
# the user must be able to suppress all log messages by redirecting stderr.
Log.setup_from_env(
  default_level: :debug,
  backend: Log::IOBackend.new(io: STDERR, dispatcher: Log::DispatchMode::Sync),
)

akh = AuthKeysHub.new

OptionParser.parse do |parser|
  parser.banner = "Usage: auth-keys-hub [arguments]"

  parser.on("--github-host=HOST", "GitHub Host (e.g. github.com)") { |value| akh.github_host = value }
  parser.on("--github-teams=TEAMS", "GitHub team names, including organization name, comma separated (e.g. acme/ops) ") { |value| akh.github_teams = value.split(",").map(&.strip) }
  parser.on("--github-token-file=PATH", "File containing the GitHub token") { |value| akh.github_token = read_file(value) }
  parser.on("--github-users=NAMES", "GitHub user names, comma separated") { |value| akh.github_users = value.split(",") }

  parser.on("--gitlab-groups=TEAMS", "GitLab group or project names, comma separated") { |value| akh.gitlab_groups = value.split(",").map(&.strip) }
  parser.on("--gitlab-host=HOST", "GitLab Host (e.g. gitlab.com)") { |value| akh.gitlab_host = value }
  parser.on("--gitlab-token-file=PATH", "File containing the GitLab token") { |value| akh.gitlab_token = read_file(value) }
  parser.on("--gitlab-users=NAMES", "GitLab user names, comma separated") { |value| akh.gitlab_users = value.split(",") }

  parser.on("--dir=PATH", "Directory for storing temporary files") { |value| akh.dir = Path.new(value) }
  parser.on("--fallback=KEY", "Key used in case of failure") { |value| akh.fallback_key = value }
  parser.on("--ttl=TIMESPAN", "Interval before refresh (e.g. 1d2h3h4s)") { |value| akh.ttl = parse_time_span(value) }
  parser.on("--user=LOGINNAME", "User requested by SSH connection") { |value| akh.login_user = value }

  parser.on("--version", "Show only version information") { puts "auth-keys-hub #{VERSION}"; exit }
  parser.on("--force", "Delete cached files first") { akh.force = true }
  parser.on("--debug", "Some logging useful for debugging") { Log.setup(Log::Severity::Debug) }
  parser.on("-h", "--help", "Show this help") { puts parser; exit }

  parser.invalid_option do |flag|
    STDERR.puts "ERROR: #{flag} is not a valid option."
    STDERR.puts parser
    exit 1
  end
end

File.open(akh.dir / "log", "a") do |log|
  Log.setup_from_env(
    default_level: :debug,
    backend: Log::IOBackend.new(io: IO::MultiWriter.new(STDERR, log), dispatcher: Log::DispatchMode::Sync),
  )

  begin
    akh.update
  rescue ex
    Log.error(exception: ex) { "Failed to update #{akh.file}" }
  end

  akh.output
end