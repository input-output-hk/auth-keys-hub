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

def write_cache(path, keys : String, **options)
  File.write(path, AuthKeysHub::CACHE_HEADER + keys, **options)
end

def cached_keys(path)
  content = File.read(path)
  unless content.starts_with?(AuthKeysHub::CACHE_HEADER)
    raise "expected #{path} to start with #{AuthKeysHub::CACHE_HEADER.inspect}, got #{content.inspect}"
  end
  content.lchop(AuthKeysHub::CACHE_HEADER)
end

def test_ssh_keygen
  Process.find_executable("ssh-keygen") || raise "ssh-keygen is required to run the specs"
end

def test_hub(ssh_keygen = test_ssh_keygen)
  AuthKeysHub.new(
    dir: Path.new(File.tempname("auth-keys-hub-unused", nil)),
    ssh_keygen: ssh_keygen,
    github_host: "github.invalid",
    gitlab_host: "gitlab.invalid",
    ttl: 15.minutes,
    retry_cooldown: 0.seconds,
    timeout: 2.seconds,
    max_attempts: 1,
    log_max_bytes: 4096_i64,
  )
end
