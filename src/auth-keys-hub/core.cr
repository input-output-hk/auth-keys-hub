require "http/client"
require "json"
require "log"
require "uri"
require "time"

lib LibC
  fun geteuid : UidT
end

struct AuthKeysHub
  def self.parse_time_span(input)
    match = /\A(?:([0-9]+)d)?(?:([0-9]+)h)?(?:([0-9]+)m)?(?:([0-9]+)s)?\z/.match(input)
    # Every group is optional, so the pattern also matches the empty string, which
    # would quietly become a zero span and mean "always refresh".
    raise ArgumentError.new("invalid timespan #{input.inspect}") if match.nil? || input.empty?
    days, hours, minutes, seconds = (1..4).map do |index|
      component = match[index]?
      next 0 unless component
      component.to_i32? || raise ArgumentError.new("timespan component exceeds #{Int32::MAX} in #{input.inspect}")
    end
    Time::Span.new(days: days, hours: hours, minutes: minutes, seconds: seconds)
  end

  # Raised when keys for a user could not be fetched, as opposed to the user
  # legitimately having no keys. The distinction decides whether an existing
  # cache file may be replaced.
  class FetchError < Exception
  end

  # Emitted once per refresh that could not see everything. Log-based alerting
  # matches this exact string, so it must not be reworded casually.
  INCOMPLETE_REFRESH = "refresh incomplete"

  struct GitlabUserKey
    include JSON::Serializable

    property title : String
    property key : String
    property usage_type : String
    property expires_at : Time?

    def viable?
      if expires_at = self.expires_at
        expires_at > Time.utc
      else
        true
      end
    end
  end

  enum Provider
    GitHub
    GitLab
  end

  record UpstreamUser, provider : Provider, name : String

  property fallback_key : String?
  getter login_name : String?
  property users = [] of UpstreamUser
  property dir : Path

  property github_host : String
  property github_users = [] of String
  property github_teams = [] of String
  getter github_token : String?
  property github_token_file : String?

  property gitlab_host : String
  property gitlab_users = [] of String
  getter gitlab_token : String?
  property gitlab_token_file : String?
  property gitlab_groups = [] of String

  # Every reason this refresh could not fully enumerate who should have access:
  # a roster listing that failed, one page of it that failed, or a user whose
  # keys could not be fetched. Any of them means the view of upstream is partial
  # and must not replace a cache built from a complete one.
  property incomplete_reasons = [] of String

  property force = false
  property ttl : Time::Span
  property retry_cooldown : Time::Span
  property timeout : Time::Span
  property max_attempts : Int32
  property log_max_bytes : Int64

  def initialize(
    *,
    @dir,
    @github_host,
    @gitlab_host,
    @ttl,
    @retry_cooldown,
    @timeout,
    @max_attempts,
    @log_max_bytes,
  )
  end

  def login_name=(value : String?)
    if value && !self.class.valid_login_name?(value)
      raise ArgumentError.new("--user expects a login name, got #{value.inspect}")
    end
    @login_name = value
  end

  private def parse_host(host : String) : URI
    URI.parse(host.includes?("://") ? host : "https://#{host}")
  end

  # github.com serves its REST API from a dedicated host, while GitHub
  # Enterprise Server serves it from /api/v3 on the configured host.
  def github_api_uri(path : String, query : String? = nil) : URI
    base_uri = parse_host(github_host)
    host = base_uri.host.not_nil!
    if host == "github.com"
      URI.new(base_uri.scheme, "api.github.com", base_uri.port, path, query)
    else
      URI.new(base_uri.scheme, host, base_uri.port, path, query)
    end
  end

  def make_client(uri : URI) : HTTP::Client
    client = HTTP::Client.new(uri: uri)
    client.connect_timeout = timeout
    client.read_timeout = timeout
    client.write_timeout = timeout
    client
  end

  def file
    if login_name
      dir / "authorized_keys_#{login_name}"
    else
      dir / "authorized_keys"
    end
  end

  def log_file
    dir / "log"
  end

  # Marks that the last refresh could not see all of upstream. Kept separate from
  # the cache file so the cache's mtime keeps meaning "when the keys were last
  # verified" rather than "when we last tried".
  def incomplete_refresh_marker
    sidecar("failed")
  end

  def lock_file
    sidecar("lock")
  end

  private def sidecar(suffix)
    dir / ".#{file.basename}.#{suffix}"
  end

  # Rotate at the threshold and retain one previous generation.
  def rotate_log
    info = File.info?(log_file)
    File.rename(log_file, "#{log_file}.1") if info && info.size >= log_max_bytes
  end

  def prepare_directory
    @dir = prepare_directory_path(dir)
  end

  private def prepare_directory_path(path : Path) : Path
    trusted_directory(path)
  rescue ex : File::NotFoundError
    raise ex if path.to_s.empty? || path == path.parent

    child = prepare_directory_path(path.parent) / path.basename
    Dir.mkdir_p(child, 0o700)
    trusted_directory(child)
  end

  private def require_trusted_directory
    @dir = trusted_directory(dir)
  end

  private def trusted_directory(path : Path) : Path
    resolved = Path.new(File.realpath(path))
    uid = LibC.geteuid.to_s
    (resolved.parents << resolved).each do |component|
      info = File.info(component, follow_symlinks: false)
      next if info.directory? && info.owner_id.in?("0", uid) &&
              !info.permissions.group_write? && !info.permissions.other_write?
      raise IO::Error.new("Untrusted cache directory #{component}: expected a directory owned by root or the effective user with group and other writes disabled")
    end
    resolved
  end

  # Logging must never break authentication: when the log file cannot be
  # opened, say why and carry on with stderr alone.
  def open_log_file : IO::FileDescriptor?
    require_trusted_directory
    rotate_log
    open_descriptor(log_file, LibC::O_WRONLY | LibC::O_APPEND | LibC::O_CREAT, 0o666)
  rescue ex
    Log.error(exception: ex) { "Cannot write to #{log_file}, logging to stderr only" }
    nil
  end

  # Read tokens after the file log opens. A configured path still matters when
  # the file supplies no credential.
  def read_tokens
    @github_token = github_token_file.try { |path| self.class.read_file(path).presence }
    @gitlab_token = gitlab_token_file.try { |path| self.class.read_file(path).presence }
  end

  def missing_token_reason(kind, source, path) : String
    if path
      "could not load the #{kind} token file #{path}: missing, unreadable, or blank; skipping #{source}"
    else
      "#{kind} #{source} are configured without a token, skipping them"
    end
  end

  def allows_login_name?(name)
    login_name ? name == login_name : true
  end

  def mark_incomplete(reason)
    incomplete_reasons << reason
  end

  def incomplete?
    incomplete_reasons.any?
  end

  def report_incomplete
    Log.warn { "#{INCOMPLETE_REFRESH}: #{incomplete_reasons.join("; ")}" }
  end

  def outdated?
    return true if File.exists?(incomplete_refresh_marker)

    cached_at = with_readable_cache { |_, info| info.modification_time }
    !cached_at || (Time.utc - cached_at) > ttl
  end

  # sshd runs us once per key a client offers, including on the probe path where
  # the client proves nothing, so an unauthenticated party controls how often we
  # are invoked. Retrying a failing refresh every time turns each connection into
  # a burst of upstream requests and keeps a rate limit alive by feeding it.
  # `--force` is an operator asking for a refresh now, so it ignores this.
  def cooling_down?
    return false if force
    info = File.info?(incomplete_refresh_marker)
    return false unless info
    (Time.utc - info.modification_time) < retry_cooldown
  end

  # Keep the cooldown marker separate from the cache TTL.
  def record_refresh_outcome(incomplete = incomplete?)
    if incomplete
      File.touch(incomplete_refresh_marker)
    else
      File.delete?(incomplete_refresh_marker)
    end
  rescue ex
    Log.error(exception: ex) { "Cannot record refresh outcome in #{incomplete_refresh_marker}" }
  end

  def refresh
    require_trusted_directory
    return unless force || outdated?

    if cooling_down?
      Log.debug { "a refresh was incomplete less than #{retry_cooldown} ago, serving cache" }
      return
    end

    File.open(lock_file, "w") do |lockfile|
      unless try_lock(lockfile)
        return if read_cache
        Log.debug { "Waiting for refresh lock #{lock_file}" }
        lockfile.flock_exclusive
      end

      # Re-check inside the lock: a process we waited for may have just
      # refreshed the cache, or just failed to. The cache is kept even when
      # forcing, so that it remains available as a fallback if the refresh fails.
      return unless force || outdated?
      return if cooling_down?

      users.clear
      incomplete_reasons.clear

      begin
        File.delete?(sidecar("tmp"))
        # Only an attempted refresh reads tokens. The CLI has opened the log.
        read_tokens

        add_upstream_users(github_users, Provider::GitHub)
        refresh_github_teams

        add_upstream_users(gitlab_users, Provider::GitLab)
        refresh_gitlab_groups

        refresh_keys
      rescue ex
        mark_incomplete(ex.message || ex.class.name)
        raise ex
      ensure
        record_refresh_outcome
        report_incomplete if incomplete?
      end
    end
  end

  private def try_lock(lockfile) : Bool
    lockfile.flock_exclusive(blocking: false)
    true
  rescue ex : IO::Error
    raise ex unless ex.os_error.in?(Errno::EAGAIN, Errno::EWOULDBLOCK)
    false
  end

  def parse_entry(entry, provider : Provider = Provider::GitHub, *, roster = false) : {String, String?}?
    parts = (provider.git_hub? ? entry.strip : entry).split(':')
    return nil unless parts.size == 1 || parts.size == 2

    value = parts[0]
    login = parts[1]?
    return nil if value.empty? || entry.includes?(',')
    return nil if login && !self.class.valid_login_name?(login)

    return nil if roster && provider.git_hub? && !value.matches?(/\A[^\/]+\/[^\/]+\z/)

    {value, login}
  end

  def reject_entry(kind, entry, shape)
    mark_incomplete("malformed #{kind} #{entry.inspect}, expected #{shape}")
  end

  def add_upstream_users(list, provider : Provider)
    list.each do |entry|
      unless parsed = parse_entry(entry, provider)
        reject_entry("user entry", entry, "name or name:login")
        next
      end

      name, login = parsed
      next if login && !allows_login_name?(login)

      users << UpstreamUser.new(provider, name)
    end
  end

  private def each_roster_entry(entries, provider, kind, shape, &)
    entries.each do |entry|
      unless parsed = parse_entry(entry, provider, roster: true)
        reject_entry(kind, entry, shape)
        next
      end

      roster, login = parsed
      next if login && !allows_login_name?(login)

      yield roster
    end
  end

  def refresh_github_teams
    each_roster_entry(github_teams, Provider::GitHub, "github team", "org/team or org/team:login") do |roster|
      unless github_token
        mark_incomplete(missing_token_reason("github", "teams", github_token_file))
        return
      end

      org, team = roster.split('/', 2)
      refresh_github_team(org, team)
    end
  end

  def refresh_github_team(org, team)
    params = URI::Params.encode({"per_page" => "100", "page" => "1"})
    uri = github_api_uri("/orgs/#{org}/teams/#{team}/members", params)
    client = make_client(uri)
    headers = HTTP::Headers{"Authorization" => "bearer #{github_token}", "User-Agent" => "auth-keys-hub"}
    loop do
      response = client.get(uri.request_target, headers: headers)
      unless response.status.ok?
        mark_incomplete("could not list github team #{org}/#{team}: #{response.status}")
        break
      end

      Array(NamedTuple(login: String)).from_json(response.body).each do |member|
        users << UpstreamUser.new(Provider::GitHub, member[:login])
      end
      next_link = /<([^>]+)>; rel="next"/.match(response.headers["Link"]? || "")
      break unless next_link
      uri = URI.parse(next_link[1])
    end
  rescue ex
    mark_incomplete("could not list github team #{org}/#{team}: #{ex.message}")
  ensure
    client.try &.close
  end

  def refresh_gitlab_groups
    each_roster_entry(gitlab_groups, Provider::GitLab, "gitlab group", "group, parent/child or group:login") do |group|
      unless gitlab_token
        mark_incomplete(missing_token_reason("gitlab", "groups", gitlab_token_file))
        return
      end

      refresh_gitlab_group(group)
    end
  end

  def refresh_gitlab_group(group)
    base = parse_host(gitlab_host)
    uri = URI.new(base.scheme, base.host, base.port, "/api/v4/groups/#{group}/members/all")
    client = make_client(uri)
    headers = HTTP::Headers{"PRIVATE-TOKEN" => gitlab_token.not_nil!}
    page = "1"
    loop do
      uri.query = URI::Params.encode({"per_page" => "100", "page" => page, "state" => "active"})
      response = client.get(uri.request_target, headers: headers)
      unless response.status.ok?
        mark_incomplete("could not list gitlab group #{group}: #{response.status}")
        break
      end

      Array(NamedTuple(username: String)).from_json(response.body).each do |member|
        users << UpstreamUser.new(Provider::GitLab, member[:username])
      end
      next_page = response.headers["x-next-page"]?.presence
      break unless next_page
      page = next_page
    end
  rescue ex
    mark_incomplete("could not list gitlab group #{group}: #{ex.message}")
  ensure
    client.try &.close
  end

  def parallel_keys(channel, user : UpstreamUser)
    lines = [] of String
    error = begin
      github = user.provider.git_hub?
      base = parse_host(github ? github_host : gitlab_host)
      path = github ? "/#{user.name}.keys" : "/api/v4/users/#{user.name}/keys"
      client = make_client(base)
      response = client.get(path)
      unless response.status.ok?
        raise FetchError.new("could not fetch keys for #{user.name}: #{response.status}")
      end

      keys = if github
               response.body.lines.reject(&.empty?)
             else
               Array(GitlabUserKey).from_json(response.body).select(&.viable?).map(&.key)
             end
      keys.each { |key| lines << "#{key} #{user.name}" }
      nil
    rescue ex
      ex
    ensure
      client.try &.close
    end
    channel.send({lines, error})
  end

  def refresh_keys
    users.sort_by! { |user| {user.name, user.provider.value} }
    users.uniq! { |user| {user.name, user.provider} }

    Log.info { "Refreshing #{file} for #{users.map(&.name).join(", ")}" } unless users.empty?

    channel = Channel({Array(String), Exception?}).new

    users.each do |user|
      spawn parallel_keys(channel, user), name: user.inspect
    end

    lines = [] of String

    users.size.times do
      keys, error = channel.receive
      lines.concat(keys)
      case error
      when FetchError
        mark_incomplete(error.to_s)
      when Exception
        Log.error(exception: error) { "Fetching keys" }
        mark_incomplete("could not fetch keys: #{error.message}")
      end
    end

    channel.close

    if incomplete?
      if with_readable_cache { true }
        Log.warn { "keeping cached #{file}" }
        return
      end

      # An empty cache records that upstream definitively granted no access.
      return if lines.empty?

      Log.warn { "no cache to fall back on, writing a partial #{file}" }
    end

    write_keys(lines)
  end

  # Write to a temporary file and rename, so readers only ever see a complete
  # file. A failed write leaves no partial file behind.
  def write_keys(lines : Array(String))
    require_trusted_directory
    tmp = sidecar("tmp")

    begin
      File.delete?(tmp)
      File.open(tmp, "w", perm: 0o600) do |fd|
        lines.each { |line| fd.puts(line) }
        fd.chmod(0o644)
        fd.fsync
      end

      File.rename(tmp, file)
      File.open(dir, &.fsync)
    ensure
      File.delete?(tmp)
    end
  end

  def output(io : IO = STDOUT) : Bool
    if cache = read_cache
      io << cache
      return true
    end

    if fallback = fallback_key
      Log.warn { "No readable cache at #{file}, serving the fallback key" }
      io.puts fallback
      return true
    end

    false
  end

  private def read_cache : String?
    with_readable_cache { |cache| cache.gets_to_end }
  end

  private def with_readable_cache(&)
    require_trusted_directory
    cache = open_descriptor(file, LibC::O_RDONLY | LibC::O_NOFOLLOW)
    begin
      info = cache.info
      unless info.file? && info.owner_id.in?("0", LibC.geteuid.to_s) &&
             !info.permissions.group_write? && !info.permissions.other_write?
        raise IO::Error.new("expected a regular file owned by root or the effective user with group and other writes disabled")
      end
      yield cache, info
    ensure
      cache.close
    end
  rescue File::NotFoundError
    nil
  rescue ex : IO::Error
    Log.warn { "Cannot read cache #{file}: #{ex.message}" }
    nil
  end

  private def open_descriptor(path, flags, permissions = 0)
    name = path.to_s.check_no_null_byte
    fd = LibC.open(name, flags | LibC::O_NONBLOCK | LibC::O_CLOEXEC, permissions)
    raise File::Error.from_errno("Cannot open file", file: name) if fd == -1

    IO::FileDescriptor.new(handle: fd)
  end

  def self.read_file(file)
    File.read(file).strip
  rescue ex
    Log.error { "reading file #{file}: #{ex.message}" }
    nil
  end

  # Login names form a single cache path component.
  def self.valid_login_name?(value)
    !value.empty? && !value.starts_with?('.') && !value.includes?('/') && !value.includes?('\0')
  end
end
