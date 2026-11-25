require "file_utils"
require "../src/auth-keys-hub/core"

def with_tempdir(&)
  dir = Path.new(File.tempname("auth-keys-hub", nil, dir: File.realpath(Dir.current)))
  Dir.mkdir(dir, 0o700)
  begin
    yield dir
  ensure
    FileUtils.rm_rf(dir)
  end
end

def test_hub
  AuthKeysHub.new(
    dir: Path.new(File.tempname("auth-keys-hub-unused", nil)),
    github_host: "github.invalid",
    gitlab_host: "gitlab.invalid",
    ttl: 15.minutes,
    retry_cooldown: 0.seconds,
    timeout: 2.seconds,
    max_attempts: 1,
    log_max_bytes: 4096_i64,
  )
end
