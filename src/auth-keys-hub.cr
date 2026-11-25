require "option_parser"
require "./auth-keys-hub/core"

module Crystal::System::FileDescriptor
  def self.from_stdio(fd)
    # Crystal normally changes the status flags on inherited pipes. Any of
    # the three standard streams can share an open file description with stderr.
    io = IO::FileDescriptor.new(handle: fd)
    if !io.closed? && io.tty?
      io.sync = true
    else
      io.flush_on_newline = true
    end
    io
  end
end

lib DiagnosticPoll
  POLLOUT = 0x0004

  struct Descriptor
    fd : LibC::Int
    events : LibC::Short
    revents : LibC::Short
  end

  {% if flag?(:linux) %}
    alias DescriptorCount = LibC::ULong
  {% else %}
    alias DescriptorCount = LibC::UInt
  {% end %}

  fun poll(descriptors : Descriptor*, count : DescriptorCount, timeout : LibC::Int) : LibC::Int
end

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

class CommandLog < Log::IOBackend
  @lock = Channel(Nil).new(1)
  @file_error_reported = false
  @command = Fiber.current

  def initialize(@file : IO::FileDescriptor?, @path : Path)
    super(io: STDERR, dispatcher: Log::DispatchMode::Direct)
  end

  def write(entry : Log::Entry) : Nil
    line = String.build do |buffer|
      formatter.format(entry, buffer)
      buffer.puts
    end
    write_stderr(line)
    return unless file = @file

    serving = Fiber.current.same?(@command)
    if serving
      select
      when @lock.send(nil)
      else
        return
      end
    else
      @lock.send(nil)
    end

    begin
      return if @file_error_reported

      if serving
        if LibC.write(file.fd, line.to_unsafe, line.bytesize) < 0
          error = Errno.value
          unless error.in?(Errno::EAGAIN, Errno::EWOULDBLOCK, Errno::EINTR)
            raise IO::Error.from_errno("log write failed")
          end
        end
      else
        file << line
        file.flush
      end
    rescue ex : IO::Error
      @file_error_reported = true
      write_stderr("Cannot write to #{@path}, logging to stderr only: #{ex.message}\n")
    ensure
      @lock.receive
    end
  end

  private def write_stderr(line : String) : Nil
    return if STDERR.closed?

    descriptor = DiagnosticPoll::Descriptor.new(fd: STDERR.fd, events: DiagnosticPoll::POLLOUT)
    offset = 0
    while offset < line.bytesize
      return unless DiagnosticPoll.poll(pointerof(descriptor), 1, 0) == 1 &&
                    descriptor.revents == DiagnosticPoll::POLLOUT

      # Keep each write within the POSIX minimum PIPE_BUF, even for long messages.
      written = LibC.write(descriptor.fd, line.to_unsafe + offset, Math.min(line.bytesize - offset, 512))
      return if written <= 0

      offset += written
    end
  end
end

def refresh_before_deadline(hub : AuthKeysHub)
  budget_seconds = hub.timeout.to_i.to_i128 * hub.max_attempts
  return if budget_seconds == 0

  display_path = hub.file
  started = Time.instant
  result = Channel(Exception?).new(1)
  refresh = hub

  # Children of an isolated context otherwise spawn in the command's context.
  key_fetches = Fiber::ExecutionContext::Concurrent.new("upstream key fetches")
  Fiber::ExecutionContext::Isolated.new("refresh", spawn_context: key_fetches) do
    refresh.refresh
    result.send(nil)
  rescue ex
    result.send(ex)
  end

  loop do
    elapsed = Time.instant - started
    remaining_ns = (budget_seconds - elapsed.to_i) * 1_000_000_000 - elapsed.nanoseconds
    break if remaining_ns <= 0

    # Keep each timer within the signed millisecond range of the OS poller.
    wait = Math.min(remaining_ns, Int32::MAX.to_i64 * 1_000_000).to_i64.nanoseconds
    select
    when ex = result.receive
      raise ex if ex
      return
    when timeout(wait)
    end
  end

  hub.expire_refresh(display_path)
  Log.warn { "Refresh deadline exceeded after #{budget_seconds}s for #{display_path}" }
end

github_host : String? = nil
gitlab_host : String? = nil
ttl : Time::Span? = nil
retry_cooldown : Time::Span? = nil
timeout : Time::Span? = nil
max_attempts : Int32? = nil
log_max_bytes : Int64? = nil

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
    parser.on("--timeout=TIMESPAN", "HTTP socket timeout (e.g. 5s, 10s). Multiply by --max-attempts for the total refresh budget, including lock wait.") { |value| timeout = AuthKeysHub.parse_time_span(value) }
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
    github_host: required_flag("--github-host", github_host),
    gitlab_host: required_flag("--gitlab-host", gitlab_host),
    ttl: required_flag("--ttl", ttl),
    retry_cooldown: required_flag("--retry-cooldown", retry_cooldown),
    timeout: required_flag("--timeout", timeout),
    max_attempts: required_flag("--max-attempts", max_attempts),
    log_max_bytes: required_flag("--log-max-bytes", log_max_bytes),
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

Log.setup_from_env(default_level: log_level, backend: CommandLog.new(nil, akh.log_file))
directory_ready = begin
  akh.prepare_directory
  true
rescue ex
  Log.error { "Could not prepare cache directory #{akh.dir}: #{ex.message}" }
  false
end
log = akh.open_log_file if directory_ready
Log.setup_from_env(default_level: log_level, backend: CommandLog.new(log, akh.log_file))

begin
  akh.login_name = login_name
  if directory_ready
    begin
      refresh_before_deadline(akh)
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
