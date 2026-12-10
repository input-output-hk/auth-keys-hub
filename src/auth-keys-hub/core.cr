require "http/client"
require "json"
require "log"
require "string_scanner"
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

  # First line of every cache. Bump the version whenever what a cache means
  # changes, not only its syntax: a cache without this exact line is rejected
  # and rebuilt, never reinterpreted. 0.1.x caches had no header and could hold
  # only the fallback key or a partial refresh. The Nix tests read the same file.
  CACHE_HEADER = {{ read_file("#{__DIR__}/cache-header") }}

  struct GitlabUserKey
    include JSON::Serializable

    property key : String
    property expires_at : Time?
    property usage_type : String = "auth"

    def viable?
      case usage_type
      when "signing"
        false
      when "auth", "auth_and_signing"
        (expires_at = self.expires_at).nil? || expires_at > Time.utc
      else
        raise FetchError.new("invalid GitLab SSH key usage_type #{usage_type.inspect}")
      end
    end
  end

  enum Provider
    GitHub
    GitLab
  end

  private class RefreshProgress
    private enum State
      Idle
      Running
      Expired
    end

    @state = State::Idle
    @lock = Sync::Mutex.new
    @validators = Set(Process).new

    def expired? : Bool
      @lock.synchronize { @state.expired? }
    end

    def start : Bool
      @lock.synchronize do
        return false if @state.expired?
        @state = State::Running
        true
      end
    end

    def finish : Bool
      @lock.synchronize do
        return false if @state.expired?
        @state = State::Idle
        true
      end
    end

    def track(child : Process) : Bool
      @lock.synchronize do
        return false if @state.expired?
        @validators.add(child)
        true
      end
    end

    def untrack(child : Process) : Nil
      @lock.synchronize { @validators.delete(child) }
    end

    def expire : Bool
      validators = @lock.synchronize do
        running = @state.running?
        @state = State::Expired
        return false unless running
        @validators.to_a
      end

      validators.each do |child|
        child.terminate(graceful: false) if child.exists?
      rescue ex
        Log.error(exception: ex) { "Could not stop OpenSSH validator #{child.pid}" }
      end
      true
    end
  end

  record UpstreamUser, provider : Provider, name : String, gitlab_id : Int64? = nil
  private alias GitLabAccount = NamedTuple(username: String, id: Int64, state: String)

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
  @refresh_progress = RefreshProgress.new

  def initialize(
    *,
    @dir,
    @ssh_keygen : String,
    @github_host,
    @gitlab_host,
    @ttl,
    @retry_cooldown,
    @timeout,
    @max_attempts,
    @log_max_bytes,
  )
    unless Path.new(@ssh_keygen).absolute?
      raise ArgumentError.new("--ssh-keygen expects an absolute path, got #{@ssh_keygen.inspect}")
    end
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
      URI.new(base_uri.scheme, host, base_uri.port, "/api/v3#{path}", query)
    end
  end

  def make_client(uri : URI) : HTTP::Client
    client = HTTP::Client.new(uri: uri)
    client.connect_timeout = timeout
    client.read_timeout = timeout
    client.write_timeout = timeout
    client
  end

  def request_with_retry(client : HTTP::Client, path : String, headers : HTTP::Headers? = nil, *, allow_not_found = false) : HTTP::Client::Response?
    # Crystal removes Content-Length when it decompresses a response.
    headers = headers.try(&.dup) || HTTP::Headers.new
    headers["Accept-Encoding"] = "identity"

    max_attempts.times do |attempt|
      response, body = client.get(path, headers: headers) do |response|
        body_io = response.body_io?
        response.consume_body_io
        {response, body_io}
      end

      if response.status.ok? || (allow_not_found && response.status.not_found?)
        if body.is_a?(HTTP::FixedLengthContent) && body.read_remaining > 0
          Log.warn { "Truncated response on #{path}: missing #{body.read_remaining} bytes, attempt #{attempt + 1}/#{max_attempts}" }
          client.close
          next
        end
        if (encoding = response.headers["Content-Encoding"]?) && encoding.downcase != "identity"
          Log.warn { "Unexpected Content-Encoding #{encoding.inspect} on #{path}" }
          return nil
        end
        return response
      end

      case response.status.code
      when 403, 429
        # Rate limits end the request. An incomplete refresh starts cooldown
        # from the marker's mtime, independently of response headers.
        if response.status.code == 429 || response.headers["x-ratelimit-remaining"]? == "0"
          Log.warn { "Rate limited on #{path}" }
        else
          Log.warn { "Request to #{path} failed: #{response.status}" }
        end
        return nil
      when 500..599
        Log.warn { "Server error #{response.status.code} on #{path}, attempt #{attempt + 1}/#{max_attempts}" }
      else
        Log.warn { "Request to #{path} failed: #{response.status}" }
        return nil
      end
    rescue ex : IO::Error | OpenSSL::SSL::Error
      Log.warn { "#{ex.class} on #{path}, attempt #{attempt + 1}/#{max_attempts}" }
      begin
        client.close
      rescue close_error : OpenSSL::SSL::Error
        Log.warn { "Could not close the connection for #{path}: #{close_error.message}" }
      end
    end

    Log.error { "All #{max_attempts} attempts exhausted for #{path}" }
    nil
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

  def expire_refresh(display_path : Path)
    return unless @refresh_progress.expire

    record_refresh_outcome(incomplete: true)
    Log.warn { "#{INCOMPLETE_REFRESH}: deadline exceeded for #{display_path}" }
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
      return if @refresh_progress.expired?
      return unless force || outdated?
      return if cooling_down?
      return unless @refresh_progress.start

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
        if @refresh_progress.finish
          record_refresh_outcome
          report_incomplete if incomplete?
        end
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

  private GITLAB_NAMESPACE_RULES   = {{ read_file("#{__DIR__}/gitlab-namespace.rules").lines }}
  private GITLAB_NAMESPACE_SEGMENT = Regex.new("\\A(?:#{GITLAB_NAMESPACE_RULES.first})\\z")
  private GITLAB_EXCLUDED_SUFFIXES = GITLAB_NAMESPACE_RULES[1..]

  def parse_entry(entry, provider : Provider = Provider::GitHub, *, roster = false) : {String, String?}?
    parts = (provider.git_hub? ? entry.strip : entry).split(':')
    return nil unless parts.size == 1 || parts.size == 2

    value = parts[0]
    login = parts[1]?
    return nil if value.empty? || entry.includes?(',')
    return nil if login && !self.class.valid_login_name?(login)

    if provider.git_lab?
      segments = roster ? value.split('/') : [value]
      return nil unless segments.all? do |segment|
                          segment.matches?(GITLAB_NAMESPACE_SEGMENT) && GITLAB_EXCLUDED_SUFFIXES.none? { |suffix| segment.ends_with?(suffix) }
                        end
    elsif roster && !value.matches?(/\A[^\/]+\/[^\/]+\z/)
      return nil
    end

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
    path = "/orgs/#{URI.encode_path_segment(org)}/teams/#{URI.encode_path_segment(team)}/members"
    uri = github_api_uri(path, params)

    client = make_client(uri)
    client.before_request do |request|
      request.headers.merge!(HTTP::Headers{
        "Accept"               => "application/vnd.github+json",
        "Authorization"        => "bearer #{github_token}",
        "User-Agent"           => "auth-keys-hub",
        "X-GitHub-Api-Version" => "2022-11-28",
      })
    end

    each_page(client, uri, "members of github team #{org}/#{team}", provider: Provider::GitHub) do |body|
      Array(NamedTuple(login: String)).from_json(body).each do |member|
        users << UpstreamUser.new(Provider::GitHub, member[:login])
      end
    end
  rescue ex : FetchError
    mark_incomplete(ex.to_s)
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
    # Nested groups arrive as `parent/child` and the API wants them as a single
    # URL-encoded path segment.
    path = "/api/v4/groups/#{URI.encode_path_segment(group)}/members/all"
    headers = HTTP::Headers{"PRIVATE-TOKEN" => gitlab_token.not_nil!}
    each_gitlab_page(path, "members of gitlab group #{group}", headers, state: "active") do |body|
      active_gitlab_accounts(body).each do |member|
        users << UpstreamUser.new(Provider::GitLab, member[:username], gitlab_account_id(member))
      end
    end
  rescue ex : FetchError
    mark_incomplete(ex.to_s)
  end

  private def active_gitlab_accounts(body)
    Array(GitLabAccount).from_json(body).select { |account| account[:state] == "active" }
  end

  private def gitlab_account_id(account : GitLabAccount) : Int64
    id = account[:id]
    raise FetchError.new("invalid GitLab account ID #{id} for #{account[:username]}") unless id > 0
    id
  end

  private def resolve_gitlab_username(name, headers) : Int64?
    id = nil
    each_gitlab_page("/api/v4/users", "account for GitLab user #{name}", headers, username: name) do |body|
      active_gitlab_accounts(body).each do |account|
        next unless account[:username].compare(name, case_insensitive: true) == 0
        candidate = gitlab_account_id(account)
        if id && id != candidate
          raise FetchError.new("multiple GitLab account IDs matched #{name.inspect}")
        end
        id = candidate
      end
    end
    id
  end

  private def each_gitlab_page(path, source, headers : HTTP::Headers? = nil, *, user_not_found = false, **filters, & : String ->)
    uri = parse_host(gitlab_host)
    uri.path = path
    uri.query = URI::Params.encode(filters.merge({per_page: "100", page: "1"}))
    each_page(make_client(uri), uri, source, headers, provider: Provider::GitLab, user_not_found: user_not_found) do |body|
      yield body
    end
  end

  private def each_page(client, uri, source, headers : HTTP::Headers? = nil, *, provider : Provider, user_not_found = false, & : String ->)
    original = uri
    page = 1
    loop do
      response = request_with_retry(client, uri.request_target, headers, allow_not_found: user_not_found && page == 1)
      raise FetchError.new("could not fetch #{source} on page #{page}") unless response

      if response.status.not_found?
        return if JSON.parse(response.body).as_h?.try(&.["message"]?) == "404 User Not Found"
        raise FetchError.new("unexpected HTTP 404 for #{source}")
      end

      yield response.body

      link_header = response.headers["Link"]?
      target = link_header.try { |header| next_link(header, uri, original) }
      link_page = target.try do |link|
        link.query_params["page"]? || raise FetchError.new("pagination Link without a page after page #{page} for #{source}")
      end
      next_page = case provider
                  in Provider::GitHub
                    link_page
                  in Provider::GitLab
                    header_page = response.headers["x-next-page"]?.presence
                    if link_header && link_page != header_page
                      raise FetchError.new("GitLab pagination headers disagree after page #{page} for #{source}")
                    end
                    header_page
                  end
      break unless next_page

      # Only `page` may change between requests: a skipped page, or a Link that
      # alters `per_page` or filters, drops members from a refresh that looks
      # complete.
      next_number = next_page.to_i32?
      unless next_number && next_number.to_i64 == page.to_i64 + 1
        raise FetchError.new("invalid #{provider} next page #{next_page.inspect} after page #{page} for #{source}")
      end
      uri = original.dup
      params = uri.query_params
      params["page"] = next_page
      uri.query_params = params
      page = next_number
    end
  rescue ex : JSON::ParseException | JSON::SerializableError
    raise FetchError.new("could not parse #{source} on page #{page}: #{ex.message}")
  rescue ex : URI::Error
    raise FetchError.new("could not parse the next page URI for #{source}: #{ex.message}")
  ensure
    client.close
  end

  private LINK_TOKEN = /[!\#$%&'*+.^_`|~0-9A-Za-z-]+/
  private LINK_WS    = /[ \t]*/

  private def next_link(header, uri, original) : URI?
    scanner = StringScanner.new(header)
    target = nil
    loop do
      scanner.skip(/[ \t,]*/)
      break if scanner.eos?
      link = scanner.scan(/<[^>]*>/) || raise FetchError.new("malformed pagination Link")
      relations = nil
      anchor = false
      scanner.skip(LINK_WS)
      while scanner.skip(';')
        scanner.skip(LINK_WS)
        parameter = scanner.scan(LINK_TOKEN) || raise FetchError.new("malformed pagination Link parameter")
        scanner.skip(LINK_WS)
        value = nil
        if scanner.skip('=')
          scanner.skip(LINK_WS)
          if quoted = scanner.scan(/"(?:[^"\\\r\n]|\\[^\r\n])*"/)
            value = quoted[1...-1].gsub(/\\(.)/, "\\1")
          else
            value = scanner.scan(LINK_TOKEN) || raise FetchError.new("malformed pagination Link value")
          end
          scanner.skip(LINK_WS)
        end
        case parameter.downcase
        when "rel"
          relations ||= (value || raise FetchError.new("missing or empty pagination Link relation")).split
        when "anchor"
          anchor = true
        end
      end
      unless relations && !relations.empty?
        raise FetchError.new("missing or empty pagination Link relation")
      end
      if relations.any? { |relation| relation.downcase == "next" }
        raise FetchError.new("ambiguous pagination Link next relation") if target || anchor
        target = uri.resolve(link[1...-1]).normalize!
        origin = original.normalize
        unless target.scheme == origin.scheme && target.host == origin.host && target.port == origin.port &&
               target.path == original.path && target.user.nil? && target.password.nil? && target.fragment.nil?
          raise FetchError.new("pagination Link changed the resource")
        end
      end
      break if scanner.eos?
      raise FetchError.new("malformed pagination Link separator") unless scanner.skip(',')
    end
    target
  end

  private def each_key_page(user : UpstreamUser, & : Array(String) ->)
    name = URI.encode_path_segment(user.name)
    case user.provider
    in Provider::GitHub
      each_github_key_page(user.name, "/#{name}.keys") { |keys| yield keys }
    in Provider::GitLab
      if (path = gitlab_token_file) && !gitlab_token
        raise FetchError.new(missing_token_reason("gitlab", "user #{user.name}", path))
      end
      headers = gitlab_token.try { |token| HTTP::Headers{"PRIVATE-TOKEN" => token} }
      id = user.gitlab_id || resolve_gitlab_username(user.name, headers)
      return unless id

      each_gitlab_page("/api/v4/users/#{id}/keys", "keys for gitlab user #{user.name}", headers, user_not_found: true) do |body|
        keys = Array(GitlabUserKey).from_json(body)
        yield keys.select(&.viable?).map(&.key)
      end
    end
  end

  private def each_github_key_page(name, path, & : Array(String) ->)
    client = make_client(parse_host(github_host))
    response = request_with_retry(client, path, allow_not_found: true)
    raise FetchError.new("Failed to fetch keys for github user #{name}") unless response

    if response.status.not_found?
      unless response.body.strip == "Not Found"
        raise FetchError.new("unexpected HTTP 404 for keys of github user #{name}")
      end
      Log.warn { "No keys for github user #{name}: HTTP 404" }
      return
    end

    yield response.body.lines
  ensure
    client.try &.close
  end

  private PUBLIC_KEY_TYPES = %w(ssh-rsa ssh-ed25519 ecdsa-sha2-nistp256 ecdsa-sha2-nistp384 ecdsa-sha2-nistp521
    sk-ssh-ed25519@openssh.com sk-ecdsa-sha2-nistp256@openssh.com)

  private def valid_public_key_line?(line : String) : Bool
    return false if @refresh_progress.expired?

    match = /\A[ \t]*([^ \t\r\n\0]+)[ \t]+([A-Za-z0-9+\/]+=*)(?:[ \t]+[^\r\n\0]*)?\z/.match(line)
    return false unless match && PUBLIC_KEY_TYPES.includes?(match[1])

    input = IO::Memory.new("#{match[1]} #{match[2]}\n")
    child = Process.new(@ssh_keygen, ["-l", "-f", "-"], input: input)
    child.terminate(graceful: false) unless @refresh_progress.track(child)
    child.wait.success?
  ensure
    @refresh_progress.untrack(child) if child
  end

  def parallel_keys(channel, user : UpstreamUser)
    lines = [] of String
    error = begin
      provider = user.provider.to_s.downcase
      raise FetchError.new("invalid #{provider} user name") if user.name.matches?(/[\r\n\0]/)

      each_key_page(user) do |keys|
        valid, invalid = keys.partition { |key| valid_public_key_line?(key) }
        valid.each { |key| lines << "#{key} #{user.name}" }
        raise FetchError.new("invalid public key for #{provider} user #{user.name}") unless invalid.empty?
      end
      nil
    rescue ex
      ex
    end
    channel.send({lines, error})
  end

  def refresh_keys
    users.sort_by! { |user| {user.name, user.provider.value, user.gitlab_id.nil? ? 1 : 0} }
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
    return if @refresh_progress.expired?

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
        fd << CACHE_HEADER
        lines.each { |line| fd.puts(line) }
        fd.chmod(0o644)
        fd.fsync
      end
      return if @refresh_progress.expired?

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
      header = cache.gets(CACHE_HEADER.bytesize)
      unless header == CACHE_HEADER
        raise IO::Error.new("expected the first line #{CACHE_HEADER.inspect}, got #{header ? header.inspect : "an empty file"}")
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
