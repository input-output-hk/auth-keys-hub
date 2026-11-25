require "spec"
require "log/spec"
require "./spec_helper"

describe "parse_time_span" do
  it "parses hours correctly" do
    AuthKeysHub.parse_time_span("1h").should eq Time::Span.new(hours: 1)
  end

  it "parses minutes correctly" do
    AuthKeysHub.parse_time_span("30m").should eq Time::Span.new(minutes: 30)
  end

  it "parses seconds correctly" do
    AuthKeysHub.parse_time_span("45s").should eq Time::Span.new(seconds: 45)
  end

  it "parses days correctly" do
    AuthKeysHub.parse_time_span("2d").should eq Time::Span.new(days: 2)
  end

  it "parses combined format" do
    span = AuthKeysHub.parse_time_span("1d2h3m4s")
    span.should eq Time::Span.new(days: 1, hours: 2, minutes: 3, seconds: 4)
  end

  it "handles empty components" do
    span = AuthKeysHub.parse_time_span("1d3m")
    span.should eq Time::Span.new(days: 1, minutes: 3)
  end

  it "raises on invalid format" do
    expect_raises(Exception, "invalid timespan") do
      AuthKeysHub.parse_time_span("invalid")
    end
  end

  it "raises on the empty string rather than yielding a zero span" do
    expect_raises(Exception, "invalid timespan") do
      AuthKeysHub.parse_time_span("")
    end
  end
end

describe AuthKeysHub do
  describe "#prepare_directory" do
    it "rejects a cache directory with a group-writable parent" do
      with_tempdir do |parent|
        dir = parent / "cache"
        Dir.mkdir(dir, 0o700)
        File.chmod(parent, 0o770)
        akh = test_hub
        akh.dir = dir

        expect_raises(IO::Error, /Untrusted cache directory/) { akh.prepare_directory }
      end
    end

    it "uses the resolved path of a trusted cache directory" do
      with_tempdir do |parent|
        dir = parent / "cache"
        Dir.mkdir(dir, 0o700)
        alias_path = parent / "alias"
        File.symlink(dir, alias_path)
        akh = test_hub
        akh.dir = alias_path

        akh.prepare_directory

        akh.dir.should eq dir
      end
    end
  end

  describe "#output" do
    it "refuses a cache symlink to an otherwise readable file" do
      with_tempdir do |dir|
        akh = test_hub
        akh.dir = dir
        akh.fallback_key = "fallback"
        target = dir / "readable"
        File.write(target, "cache fixture\n", perm: 0o600)
        File.symlink(target, akh.file)

        io = IO::Memory.new
        akh.output(io).should be_true
        io.to_s.should eq "fallback\n"
      end
    end

    it "requires cache files to have group and other writes disabled" do
      with_tempdir do |dir|
        akh = test_hub
        akh.dir = dir
        akh.fallback_key = "fallback"
        File.write(akh.file, "cache fixture\n")

        [0o664, 0o646].each do |mode|
          File.chmod(akh.file, mode)
          io = IO::Memory.new
          akh.output(io).should be_true
          io.to_s.should eq "fallback\n"
        end
      end
    end

    it "serves the fallback when the cache directory is group or world writable" do
      with_tempdir do |dir|
        akh = test_hub
        akh.dir = dir
        File.write(akh.file, "cached-key\n")
        akh.fallback_key = "fallback"

        [0o720, 0o702].each do |mode|
          File.chmod(dir, mode)
          io = IO::Memory.new
          akh.output(io).should be_true
          io.to_s.should eq "fallback\n"
        end
      end
    end

    it "refuses to refresh in a group-writable directory" do
      with_tempdir do |dir|
        akh = test_hub
        akh.dir = dir
        File.chmod(dir, 0o720)

        expect_raises(IO::Error, /cache directory/) { akh.refresh }
        File.exists?(akh.lock_file).should be_false
        File.exists?(akh.file).should be_false
      end
    end

    it "serves one cache or fallback source, including an empty cache" do
      with_tempdir do |dir|
        akh = test_hub
        akh.dir = dir
        io = IO::Memory.new

        akh.output(io).should be_false
        io.to_s.should be_empty

        akh.fallback_key = "fallback"
        akh.output(io).should be_true
        io.to_s.should eq "fallback\n"

        io.clear
        File.write(akh.file, "unreadable-key alice\n")
        File.chmod(akh.file, 0o000)
        expect_raises(File::AccessDeniedError) { File.read(akh.file) }
        akh.output(io).should be_true
        io.to_s.should eq "fallback\n"
        File.chmod(akh.file, 0o600)

        io.clear
        File.write(akh.file, "cached-key alice\n")
        akh.output(io).should be_true
        io.to_s.should eq "cached-key alice\n"

        io.clear
        File.write(akh.file, "")
        akh.output(io).should be_true
        io.to_s.should be_empty
      end
    end
  end

  describe "#file" do
    it "rejects invalid login names at assignment" do
      akh = test_hub
      ["", "../root"].each do |name|
        expect_raises(ArgumentError, /login name/) { akh.login_name = name }
      end
    end

    it "returns generic path without a login name" do
      akh = test_hub
      akh.dir = Path.new("/tmp/test")
      akh.file.should eq Path.new("/tmp/test/authorized_keys")
    end

    it "returns user-specific path with a login name" do
      akh = test_hub
      akh.dir = Path.new("/tmp/test")
      akh.login_name = "alice"
      akh.file.should eq Path.new("/tmp/test/authorized_keys_alice")
    end
  end

  it "keeps cache names with sidecar suffixes independent" do
    with_tempdir do |dir|
      alice = test_hub
      alice.dir = dir
      alice.login_name = "alice"
      alice.force = true

      ["failed", "lock", "tmp"].each do |suffix|
        other = alice
        other.login_name = "alice.#{suffix}"
        File.write(other.file, "other-cache\n")
      end

      alice.refresh

      ["failed", "lock", "tmp"].each do |suffix|
        other = alice
        other.login_name = "alice.#{suffix}"
        File.exists?(other.file).should be_true
        File.read(other.file).should eq "other-cache\n"
      end
    end
  end

  describe "#rotate_log" do
    it "moves the log aside once it reaches the limit" do
      with_tempdir do |test_dir|
        akh = test_hub
        akh.dir = test_dir
        akh.log_max_bytes = 8

        File.write(akh.log_file, "0123456789")
        akh.rotate_log

        File.exists?(akh.log_file).should be_false
        File.read("#{akh.log_file}.1").should eq "0123456789"
      end
    end

    it "keeps a log below the limit in place" do
      with_tempdir do |test_dir|
        akh = test_hub
        akh.dir = test_dir
        akh.log_max_bytes = 1024

        File.write(akh.log_file, "small")
        akh.rotate_log

        File.read(akh.log_file).should eq "small"
        File.exists?("#{akh.log_file}.1").should be_false
      end
    end
  end

  describe "#write_keys" do
    it "writes keys in order and replaces the cache" do
      with_tempdir do |test_dir|
        akh = test_hub
        akh.dir = test_dir
        File.write(akh.file, "old-key alice\n")
        tmp = (akh.dir / ".#{akh.file.basename}.tmp").to_s
        File.write(tmp, "abandoned write\n", perm: 0o600)

        akh.write_keys(["key-a alice", "key-b bob"])

        File.read(akh.file).should eq "key-a alice\nkey-b bob\n"
        File.info(akh.file).permissions.value.should eq 0o644
        File.exists?(tmp).should be_false
      end
    end

    it "cleans up the written temporary file when renaming it fails" do
      with_tempdir do |dir|
        akh = test_hub
        akh.dir = dir
        Dir.mkdir(akh.file)

        expect_raises(File::Error, /renam/i) do
          akh.write_keys(["key-a alice"])
        end
        File.exists?((akh.dir / ".#{akh.file.basename}.tmp").to_s).should be_false
        File.directory?(akh.file).should be_true
      end
    end
  end

  describe "#refresh_keys" do
    it "leaves the cache alone when the roster could not be read" do
      with_tempdir do |test_dir|
        akh = test_hub
        akh.dir = test_dir
        File.write(akh.file, "cached-key alice\n")

        akh.mark_incomplete("could not list members of github team acme/ops")
        akh.refresh_keys

        File.read(akh.file).should eq "cached-key alice\n"
      end
    end

    it "writes an empty cache when a complete refresh finds no matching users" do
      with_tempdir do |test_dir|
        akh = test_hub
        akh.dir = test_dir
        akh.ttl = 5.minutes
        File.write(akh.file, "cached-key alice\n")

        akh.refresh_keys

        File.read(akh.file).should be_empty
        akh.outdated?.should be_false
      end
    end
  end

  describe "#refresh" do
    it "replaces a fresh cache that was rejected by the file checks" do
      with_tempdir do |dir|
        akh = test_hub
        akh.dir = dir
        File.write(akh.file, "rejected cache\n", perm: 0o600)
        File.chmod(akh.file, 0o666)

        akh.refresh

        File.read(akh.file).should be_empty
        File.info(akh.file).permissions.group_write?.should be_false
      end
    end

    it "removes only the requested login's abandoned cache write" do
      with_tempdir do |dir|
        akh = test_hub
        akh.dir = dir
        akh.login_name = "alice"
        akh.github_teams = ["malformed"]
        abandoned = dir / ".authorized_keys_alice.tmp"
        File.touch(abandoned)
        files = ["alice.upstream-key.other", "bob"].flat_map do |login|
          other = akh
          other.login_name = login
          [other.file, other.lock_file, other.incomplete_refresh_marker, dir / ".#{other.file.basename}.tmp"]
        end
        files.each { |path| File.write(path, path.basename) }

        akh.refresh

        File.exists?(abandoned).should be_false
        files.each { |path| File.read(path).should eq path.basename }
      end
    end

    it "records an incomplete refresh when committing the cache raises" do
      with_tempdir do |dir|
        akh = test_hub
        akh.dir = dir
        akh.retry_cooldown = 30.seconds
        akh.force = true
        Dir.mkdir(akh.file)

        Log.capture do |logs|
          expect_raises(File::Error) { akh.refresh }
          File.file?(akh.incomplete_refresh_marker).should be_true
          logs.check(:warn, /refresh incomplete: .*renam/i)
        end

        akh.force = false
        akh.cooling_down?.should be_true
        akh.refresh
      end
    end

    it "returns while another refresh holds the lock and an empty cache is readable" do
      with_tempdir do |dir|
        akh = test_hub
        akh.dir = dir
        akh.ttl = 0.seconds
        File.write(akh.file, "")
        File.touch(akh.file, Time.utc - 1.hour)

        finished = Channel(Exception?).new(1)
        completed_while_locked = File.open(akh.lock_file, "w") do |lock|
          lock.flock_exclusive
          spawn do
            akh.refresh
            finished.send(nil)
          rescue ex
            finished.send(ex)
          end

          select
          when ex = finished.receive
            raise ex if ex
            true
          when timeout(500.milliseconds)
            false
          end
        end
        if !completed_while_locked && (ex = finished.receive)
          raise ex
        end
        completed_while_locked.should be_true
        io = IO::Memory.new
        akh.output(io).should be_true
        io.to_s.should be_empty
      end
    end

    it "keeps even a fresh cache until the retry cooldown ends" do
      with_tempdir do |test_dir|
        akh = test_hub
        akh.dir = test_dir
        akh.ttl = 5.minutes
        akh.retry_cooldown = 30.seconds
        File.write(akh.file, "cached-key alice\n")
        File.touch(akh.incomplete_refresh_marker)

        akh.refresh

        File.read(akh.file).should eq "cached-key alice\n"
        akh.outdated?.should be_true

        akh.retry_cooldown = AuthKeysHub.parse_time_span("0s")
        akh.refresh

        File.read(akh.file).should be_empty
        File.exists?(akh.incomplete_refresh_marker).should be_false
        akh.outdated?.should be_false
      end
    end
  end

  describe "#incomplete?" do
    it "is false for a fresh refresh" do
      test_hub.incomplete?.should be_false
    end

    it "records every reason it was given" do
      akh = test_hub
      akh.mark_incomplete("first")
      akh.mark_incomplete("second")
      akh.incomplete?.should be_true
      akh.incomplete_reasons.should eq ["first", "second"]
    end
  end

  describe "#cooling_down?" do
    it "is false without an incomplete refresh marker" do
      with_tempdir do |dir|
        akh = test_hub
        akh.dir = dir / "missing"
        akh.cooling_down?.should be_false
      end
    end

    it "is true while a recent failure is remembered" do
      with_tempdir do |test_dir|
        akh = test_hub
        akh.dir = test_dir
        akh.retry_cooldown = Time::Span.new(hours: 1)
        File.touch(akh.incomplete_refresh_marker)

        akh.cooling_down?.should be_true
      end
    end

    it "is false once the cooldown has elapsed" do
      with_tempdir do |test_dir|
        akh = test_hub
        akh.dir = test_dir
        akh.retry_cooldown = Time::Span.new(seconds: 1)
        File.touch(akh.incomplete_refresh_marker)
        sleep 2.seconds

        akh.cooling_down?.should be_false
      end
    end

    it "never blocks an operator forcing a refresh" do
      with_tempdir do |test_dir|
        akh = test_hub
        akh.dir = test_dir
        akh.retry_cooldown = Time::Span.new(hours: 1)
        akh.force = true
        File.touch(akh.incomplete_refresh_marker)

        akh.cooling_down?.should be_false
      end
    end
  end

  describe "#record_refresh_outcome" do
    it "clears the marker after a refresh that saw everything" do
      with_tempdir do |test_dir|
        akh = test_hub
        akh.dir = test_dir
        File.touch(akh.incomplete_refresh_marker)

        akh.record_refresh_outcome

        File.exists?(akh.incomplete_refresh_marker).should be_false
      end
    end

    it "records a marker after an incomplete refresh" do
      with_tempdir do |test_dir|
        akh = test_hub
        akh.dir = test_dir
        akh.mark_incomplete("could not list members of github team acme/ops")

        akh.record_refresh_outcome

        File.exists?(akh.incomplete_refresh_marker).should be_true
      end
    end
  end

  describe "#allows_login_name?" do
    it "allows any user without a login name" do
      akh = test_hub
      akh.allows_login_name?("alice").should be_true
      akh.allows_login_name?("bob").should be_true
    end

    it "only allows matching user with a login name" do
      akh = test_hub
      akh.login_name = "alice"
      akh.allows_login_name?("alice").should be_true
      akh.allows_login_name?("bob").should be_false
    end
  end

  describe "#outdated?" do
    it "returns true when file does not exist" do
      with_tempdir do |dir|
        akh = test_hub
        akh.dir = dir / "missing"
        akh.outdated?.should be_true
      end
    end

    it "returns true when file is older than ttl" do
      with_tempdir do |test_dir|
        akh = test_hub
        akh.dir = test_dir
        akh.ttl = Time::Span.new(seconds: 1)

        File.write(akh.file, "test")
        sleep 2.seconds

        akh.outdated?.should be_true
      end
    end
  end
end

describe "valid_login_name?" do
  it "accepts plausible login names" do
    AuthKeysHub.valid_login_name?("alice").should be_true
    AuthKeysHub.valid_login_name?("build-agent").should be_true
    AuthKeysHub.valid_login_name?("alice.smith_1").should be_true
    AuthKeysHub.valid_login_name?("someone@example.com").should be_true
    AuthKeysHub.valid_login_name?("name$").should be_true
    AuthKeysHub.valid_login_name?("-flag").should be_true
  end

  it "rejects names that would escape the cache directory" do
    AuthKeysHub.valid_login_name?("../root").should be_false
    AuthKeysHub.valid_login_name?("a/b").should be_false
    AuthKeysHub.valid_login_name?(".alice").should be_false
    AuthKeysHub.valid_login_name?("alice\0bob").should be_false
  end
end

describe "read_file" do
  it "reads existing file and strips whitespace" do
    with_tempdir do |dir|
      test_file = dir / "test-file"
      File.write(test_file, "  content  \n")
      AuthKeysHub.read_file(test_file).should eq "content"
    end
  end

  it "returns nil for non-existent file" do
    with_tempdir do |dir|
      AuthKeysHub.read_file(dir / "missing").should be_nil
    end
  end
end
