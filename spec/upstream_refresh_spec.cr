require "./spec_helper"
require "base64"
require "log/spec"
require "spec"
require "../nixosTests/mock-server"

TEST_ALICE_KEY = File.read(File.join(__DIR__, "../nixosTests/mock-responses/github/alice.keys")).chomp
TEST_BOB_KEY   = File.read(File.join(__DIR__, "../nixosTests/mock-responses/github/bob.keys")).chomp

def with_mock_upstream(ssh_keygen = test_ssh_keygen, &)
  with_tempdir do |dir|
    Dir.mkdir(dir / "github")
    Dir.mkdir(dir / "gitlab")
    File.write(dir / "gitlab/dave-user.json", [{username: "dave", id: 82, state: "active"}].to_json)
    server = MockServer.new(dir.to_s).http_server
    address = server.bind_tcp("127.0.0.1", 0)
    stopped = Channel(Nil).new(1)
    spawn do
      server.listen
    ensure
      stopped.send(nil)
    end
    Fiber.yield

    akh = test_hub(ssh_keygen)
    akh.dir = dir
    akh.github_host = akh.gitlab_host = "http://127.0.0.1:#{address.port}"
    token_file = dir / "test-token"
    File.write(token_file, "test-token\n")
    akh.github_token_file = akh.gitlab_token_file = token_file.to_s
    yield akh
  ensure
    server.try &.close
    stopped.try &.receive
  end
end

def expect_incomplete_refresh_preserves_cache(akh, *messages)
  write_cache(akh.file, "cached-key alice\n")
  File.touch(akh.file, Time.utc - 2.hours)
  cached_at = File.info(akh.file).modification_time

  Log.capture do |logs|
    akh.refresh

    cached_keys(akh.file).should eq "cached-key alice\n"
    File.info(akh.file).modification_time.should eq cached_at
    File.exists?(akh.incomplete_refresh_marker).should be_true
    messages.each { |message| logs.check(:warn, message) }
  end
end

describe "upstream refresh" do
  it "writes a partial result when the fresh cache is rejected" do
    with_mock_upstream do |akh|
      akh.github_teams = ["malformed"]
      akh.github_users = ["alice"]
      File.write(akh.dir / "github/alice.keys", "#{TEST_ALICE_KEY}\n")
      write_cache(akh.file, "rejected cache\n")
      File.chmod(akh.file, 0o666)

      akh.refresh

      cached_keys(akh.file).should eq "#{TEST_ALICE_KEY} alice\n"
      File.exists?(akh.incomplete_refresh_marker).should be_true
    end
  end

  {"missing" => nil, "blank" => " \n"}.each do |problem, content|
    it "preserves the cache when a configured GitLab token file is #{problem}" do
      with_mock_upstream do |akh|
        akh.gitlab_users = ["dave"]
        token = akh.dir / "gitlab-token"
        File.write(token, content) if content
        akh.gitlab_token_file = token.to_s
        File.write(akh.dir / "gitlab/dave-user.json", "[]")

        expect_incomplete_refresh_preserves_cache(akh, /refresh incomplete: could not load the gitlab token file/)
      end
    end
  end

  it "uses an anonymous GitLab lookup when there is no token file configured" do
    with_mock_upstream do |akh|
      akh.gitlab_users = ["dave"]
      akh.gitlab_token_file = nil
      File.write(akh.dir / "gitlab/82-keys.json", [{key: TEST_BOB_KEY}].to_json)

      akh.refresh

      cached_keys(akh.file).should eq "#{TEST_BOB_KEY} dave\n"
      File.exists?(akh.incomplete_refresh_marker).should be_false
    end
  end

  it "looks up a numeric GitLab username case-insensitively before fetching keys by ID" do
    with_mock_upstream do |akh|
      akh.gitlab_users = ["42", "DAVE"]
      File.write(akh.dir / "gitlab/42-user.json", [{username: "42", id: 81, state: "active"}].to_json)
      File.write(akh.dir / "gitlab/81-keys.json", [{key: TEST_ALICE_KEY}].to_json)
      page = akh.dir / "gitlab/dave-user.json"
      File.write(page, [{username: "other", id: 900, state: "active"}].to_json)
      File.write("#{page}.next", "2")
      File.write("#{page}.2", [{username: "dave", id: 82, state: "active"}].to_json)
      File.write(akh.dir / "gitlab/82-keys.json", [{key: TEST_BOB_KEY}].to_json)

      akh.refresh

      File.exists?(akh.incomplete_refresh_marker).should be_false
      cached_keys(akh.file).lines.sort.should eq ["#{TEST_ALICE_KEY} 42", "#{TEST_BOB_KEY} DAVE"].sort
    end
  end

  it "fetches GitLab roster keys from the roster's numeric ID" do
    with_mock_upstream do |akh|
      akh.gitlab_groups = ["testgroup"]
      File.write(akh.dir / "gitlab/group-page1.json", [{username: "carol", id: 82, state: "active"}].to_json)
      File.write(akh.dir / "gitlab/82-keys.json", [{key: TEST_BOB_KEY}].to_json)

      akh.refresh

      File.exists?(akh.incomplete_refresh_marker).should be_false
      cached_keys(akh.file).should eq "#{TEST_BOB_KEY} carol\n"
    end
  end

  {"username lookup", "group roster"}.each do |source|
    it "revokes a blocked GitLab account returned by #{source}" do
      with_mock_upstream do |akh|
        account = if source == "username lookup"
                    akh.gitlab_users = ["dave"]
                    akh.dir / "gitlab/dave-user.json"
                  else
                    akh.gitlab_groups = ["testgroup"]
                    akh.dir / "gitlab/group-page1.json"
                  end
        File.write(account, [{username: "dave", id: 82, state: "active"}].to_json)
        File.write(akh.dir / "gitlab/82-keys.json", [{key: TEST_BOB_KEY}].to_json)
        akh.force = true

        akh.refresh
        cached_keys(akh.file).should eq "#{TEST_BOB_KEY} dave\n"

        File.write(account, [{username: "dave", id: 82, state: "blocked"}].to_json)
        akh.refresh

        File.exists?(akh.incomplete_refresh_marker).should be_false
        cached_keys(akh.file).should be_empty
      end
    end
  end

  it "filters signing-only GitLab keys and accepts authentication keys" do
    with_mock_upstream do |akh|
      akh.gitlab_users = ["dave"]
      keys = [{key: TEST_ALICE_KEY, usage_type: "signing"}, {key: TEST_BOB_KEY, usage_type: "auth_and_signing"}]
      File.write(akh.dir / "gitlab/82-keys.json", keys.to_json)

      akh.refresh

      cached_keys(akh.file).should eq "#{TEST_BOB_KEY} dave\n"
      File.exists?(akh.incomplete_refresh_marker).should be_false
    end
  end

  it "marks an unknown GitLab key usage incomplete" do
    with_mock_upstream do |akh|
      akh.gitlab_users = ["dave"]
      File.write(akh.dir / "gitlab/82-keys.json", [{key: TEST_ALICE_KEY, usage_type: "unknown"}].to_json)

      expect_incomplete_refresh_preserves_cache(akh, /invalid GitLab SSH key usage_type/)
    end
  end

  it "follows an unquoted GitHub next relation alongside other link parameters" do
    with_mock_upstream do |akh|
      akh.github_teams = ["testorg/testteam"]
      page = akh.dir / "github/teams-page1.json"
      File.write(page, "[]")
      File.write("#{page}.2", %([{"login":"bob"}]))
      File.write(akh.dir / "github/bob.keys", "#{TEST_BOB_KEY}\n")
      File.write("#{page}.link", %(<?page=2>; title="next, page"; rel=next, <?page=2>; rel="last"))

      akh.refresh

      cached_keys(akh.file).should eq "#{TEST_BOB_KEY} bob\n"
      File.exists?(akh.incomplete_refresh_marker).should be_false
    end
  end

  {"missing" => %(<?page=2>; title="next page"), "empty" => %(<?page=2>; rel="")}.each do |problem, link|
    it "marks a GitHub pagination Link incomplete when the relation is #{problem}" do
      with_mock_upstream do |akh|
        page = akh.dir / "github/teams-page1.json"
        File.write(page, "[]")
        File.write("#{page}.link", link)
        akh.read_tokens

        akh.refresh_github_team("testorg", "testteam")

        akh.incomplete_reasons.should eq ["missing or empty pagination Link relation"]
      end
    end
  end

  it "preserves the cache when GitHub points pagination at a different resource" do
    with_mock_upstream do |akh|
      akh.github_teams = ["testorg/testteam"]
      page = akh.dir / "github/teams-page1.json"
      File.write(page, "[]")
      File.write("#{page}.link", %(</bob.keys?page=2>; rel="next"))
      File.write(akh.dir / "github/bob.keys.2", "[]")

      expect_incomplete_refresh_preserves_cache(akh, /pagination Link changed the resource/)
    end
  end

  it "marks a missing or conflicting GitLab X-Next-Page incomplete when Link has next" do
    with_mock_upstream do |akh|
      akh.gitlab_groups = ["testgroup"]
      page = akh.dir / "gitlab/group-page1.json"
      File.write(page, "[]")
      File.write("#{page}.2", "[]")
      File.write("#{page}.link", %(<?page=2>; rel=next))
      expect_incomplete_refresh_preserves_cache(akh, /pagination headers disagree/)

      akh.force = true
      File.write("#{page}.next", "3")
      expect_incomplete_refresh_preserves_cache(akh, /pagination headers disagree/)
    end
  end

  it "marks a GitLab page jump incomplete" do
    with_mock_upstream do |akh|
      akh.gitlab_groups = ["testgroup"]
      page = akh.dir / "gitlab/group-page1.json"
      File.write(page, "[]")
      File.write("#{page}.3", "[]")
      File.write("#{page}.next", "3")

      expect_incomplete_refresh_preserves_cache(akh, /invalid GitLab next page "3" after page 1/)
    end
  end

  it "preserves the cache when a GitHub key is truncated inside the wire payload" do
    with_mock_upstream do |akh|
      akh.github_users = ["alice"]
      type, encoded, _ = TEST_ALICE_KEY.split(' ', 3)
      wire = Base64.decode(encoded)
      File.write(akh.dir / "github/alice.keys", "#{type} #{Base64.strict_encode(wire[0, wire.size - 1])}\n")

      expect_incomplete_refresh_preserves_cache(akh, /invalid public key for github user alice/)
    end
  end

  it "preserves the cache when the configured key validator rejects a public key" do
    rejecting_validator = Process.find_executable("false") || raise "false is required to run this spec"
    with_mock_upstream(rejecting_validator) do |akh|
      akh.github_users = ["alice"]
      File.write(akh.dir / "github/alice.keys", "#{TEST_ALICE_KEY}\n")

      expect_incomplete_refresh_preserves_cache(akh, /invalid public key for github user alice/)
    end
  end

  it "preserves the cache for a non-provider GitHub 404" do
    with_mock_upstream do |akh|
      akh.github_users = ["alice"]
      page = akh.dir / "github/alice.keys"
      File.write(page, "<html>Not Found</html>")
      File.write("#{page}.status", "404")

      expect_incomplete_refresh_preserves_cache(akh, /unexpected HTTP 404/)
    end
  end

  it "revokes on a GitLab user-not-found 404 or an empty exact username lookup" do
    with_mock_upstream do |akh|
      akh.gitlab_users = ["dave", "charlie"]
      File.write(akh.dir / "gitlab/charlie-user.json", "[]")
      page = akh.dir / "gitlab/82-keys.json"
      File.write(page, %({"message":"404 User Not Found"}))
      File.write("#{page}.status", "404")
      write_cache(akh.file, "old keys\n")
      akh.force = true

      akh.refresh

      cached_keys(akh.file).should be_empty
      File.exists?(akh.incomplete_refresh_marker).should be_false
    end
  end

  it "preserves the cache for a GitLab 404 without the user-not-found message" do
    with_mock_upstream do |akh|
      akh.gitlab_users = ["dave"]
      page = akh.dir / "gitlab/82-keys.json"
      File.write(page, %({"message":"404 Not Found"}))
      File.write("#{page}.status", "404")

      expect_incomplete_refresh_preserves_cache(akh, /unexpected HTTP 404/)
    end
  end

  it "preserves the cache when GitHub returns a non-key body with status 200" do
    with_mock_upstream do |akh|
      akh.github_users = ["alice"]
      File.write(akh.dir / "github/alice.keys", "<html>Sign in</html>\n")

      expect_incomplete_refresh_preserves_cache(akh, /refresh incomplete: invalid public key for github user alice/)
    end
  end

  it "preserves the cache when a GitLab public key contains an embedded newline" do
    with_mock_upstream do |akh|
      akh.gitlab_users = ["dave"]
      body = [{key: "#{TEST_ALICE_KEY}\nsecond line"}].to_json
      File.write(akh.dir / "gitlab/82-keys.json", body)

      expect_incomplete_refresh_preserves_cache(akh, /refresh incomplete: invalid public key for gitlab user dave/)
    end
  end

  it "includes the non-default port in the GitHub roster Host header on each page" do
    with_mock_upstream do |akh|
      akh.github_teams = ["testorg/testteam"]
      page = akh.dir / "github/teams-page1.json"
      File.write(page, "[]")
      File.write("#{page}.2", %([{"login":"bob"}]))
      File.write(akh.dir / "github/bob.keys", "#{TEST_BOB_KEY}\n")
      File.write("#{page}.link", %(</api/v3/orgs/testorg/teams/testteam/members?per_page=100&page=2>; rel="next"))
      host = URI.parse(akh.github_host).authority
      File.write("#{page}.host", host)
      File.write("#{page}.2.host", host)

      akh.refresh

      cached_keys(akh.file).should eq "#{TEST_BOB_KEY} bob\n"
      File.exists?(akh.incomplete_refresh_marker).should be_false
    end
  end

  it "revokes keys when a GitHub user's public key endpoint returns 404" do
    with_mock_upstream do |akh|
      akh.github_users = ["alice", "bob"]
      File.write(akh.dir / "github/bob.keys", "#{TEST_BOB_KEY}\n")
      write_cache(akh.file, "alice-key alice\nold-bob-key bob\n")
      File.touch(akh.file, Time.utc - 2.hours)

      Log.capture do |logs|
        akh.refresh
        cached_keys(akh.file).should eq "#{TEST_BOB_KEY} bob\n"
        File.exists?(akh.incomplete_refresh_marker).should be_false
        logs.check(:warn, /github user alice.*404/i)
      end
    end
  end

  it "marks a skipped GitHub Link page incomplete" do
    with_mock_upstream do |akh|
      akh.github_teams = ["testorg/testteam"]
      page = akh.dir / "github/teams-page1.json"
      File.write(page, %([{"login":"alice"}]))
      File.write("#{page}.3", %([{"login":"bob"}]))
      File.write(akh.dir / "github/alice.keys", "#{TEST_ALICE_KEY}\n")
      File.write(akh.dir / "github/bob.keys", "#{TEST_BOB_KEY}\n")
      File.write("#{page}.link", %(</api/v3/orgs/testorg/teams/testteam/members?per_page=100&page=3>; rel="next"))

      expect_incomplete_refresh_preserves_cache(akh, /refresh incomplete: invalid GitHub next page "3" after page 1/)
    end
  end

  it "requests the next GitHub page with the original query, whatever else the Link changes" do
    with_mock_upstream do |akh|
      akh.github_teams = ["testorg/testteam"]
      page = akh.dir / "github/teams-page1.json"
      File.write(page, "[]")
      File.write("#{page}.link", %(<?per_page=1&page=2>; rel="next"))
      File.write("#{page}.2", %([{"login":"bob"}]))
      File.write("#{page}.2.query", "per_page=100&page=2")
      File.write(akh.dir / "github/bob.keys", "#{TEST_BOB_KEY}\n")

      akh.refresh

      cached_keys(akh.file).should eq "#{TEST_BOB_KEY} bob\n"
      File.exists?(akh.incomplete_refresh_marker).should be_false
    end
  end

  it "does not keep a 0.1.x cache through an incomplete refresh" do
    with_mock_upstream do |akh|
      akh.github_teams = ["testorg/testteam"]
      akh.fallback_key = "new-fallback"
      File.touch(akh.dir / "github/teams-page1.json.disconnect")
      File.write(akh.file, "retired-fallback\n")

      akh.refresh

      File.exists?(akh.incomplete_refresh_marker).should be_true
      io = IO::Memory.new
      akh.output(io).should be_true
      io.to_s.should eq "new-fallback\n"
    end
  end

  it "marks a non-increasing GitHub Link page incomplete" do
    with_mock_upstream do |akh|
      akh.github_teams = ["testorg/testteam"]
      page = akh.dir / "github/teams-page1.json"
      File.write(page, "[]")
      File.write("#{page}.0", "[]")
      File.write("#{page}.link", %(</api/v3/orgs/testorg/teams/testteam/members?per_page=100&page=0>; rel="next"))

      expect_incomplete_refresh_preserves_cache(akh, /refresh incomplete: invalid GitHub next page "0" after page 1/)
    end
  end

  it "preserves the cache when a GitHub key body ends before Content-Length" do
    with_mock_upstream do |akh|
      akh.github_users = ["alice"]
      page = akh.dir / "github/alice.keys"
      File.write(page, "one-key\n")
      File.write("#{page}.length", "128")

      expect_incomplete_refresh_preserves_cache(akh, /refresh incomplete: Failed to fetch keys for github user alice/)
    end
  end

  it "records a cooldown after the GitHub roster disconnects before headers" do
    with_mock_upstream do |akh|
      akh.github_teams = ["testorg/testteam"]
      akh.max_attempts = 2
      akh.retry_cooldown = 30.seconds
      File.touch(akh.dir / "github/teams-page1.json.disconnect")

      expect_incomplete_refresh_preserves_cache(akh,
        /IO::EOFError on .*attempt 1\/2/,
        /IO::EOFError on .*attempt 2\/2/,
        /refresh incomplete: could not fetch members of github team testorg\/testteam/)

      Log.capture do |logs|
        akh.refresh
        logs.next(:debug, /serving cache/)
        logs.empty
      end
    end
  end

  it "caches GitLab key pages as they become available and revokes removed keys" do
    with_mock_upstream do |akh|
      akh.gitlab_users = ["dave"]
      akh.ttl = 5.minutes
      akh.retry_cooldown = 30.seconds
      page = akh.dir / "gitlab/82-keys.json"
      File.write(page, [{key: TEST_ALICE_KEY}].to_json)
      File.write("#{page}.next", "2")

      akh.refresh

      cached_keys(akh.file).should eq "#{TEST_ALICE_KEY} dave\n"
      File.exists?(akh.incomplete_refresh_marker).should be_true
      akh.outdated?.should be_true

      File.write("#{page}.2", [{key: TEST_BOB_KEY}].to_json)
      akh.retry_cooldown = AuthKeysHub.parse_time_span("0s")
      akh.refresh

      cached_keys(akh.file).should eq "#{TEST_ALICE_KEY} dave\n#{TEST_BOB_KEY} dave\n"
      File.exists?(akh.incomplete_refresh_marker).should be_false

      File.write(page, "[]")
      File.delete("#{page}.next")
      akh.force = true
      akh.refresh

      cached_keys(akh.file).should be_empty
      akh.outdated?.should be_false
    end
  end

  it "marks a non-increasing GitLab page incomplete" do
    with_mock_upstream do |akh|
      akh.gitlab_groups = ["testgroup"]
      File.write(akh.dir / "gitlab/group-page1.json", "[]")
      File.write(akh.dir / "gitlab/group-page1.json.next", "1")

      expect_incomplete_refresh_preserves_cache(akh, /refresh incomplete: invalid GitLab next page "1"/)
    end
  end

  it "marks a decreasing GitLab page incomplete" do
    with_mock_upstream do |akh|
      akh.gitlab_groups = ["testgroup"]
      page = akh.dir / "gitlab/group-page1.json"
      File.write(page, "[]")
      File.write("#{page}.next", "2")
      File.write("#{page}.2", "[]")
      File.write("#{page}.2.next", "1")

      expect_incomplete_refresh_preserves_cache(akh, /refresh incomplete: invalid GitLab next page "1" after page 2/)
    end
  end

  it "marks malformed GitHub roster JSON incomplete" do
    with_mock_upstream do |akh|
      akh.github_teams = ["testorg/testteam"]
      File.write(akh.dir / "github/teams-page1.json", "not JSON")

      expect_incomplete_refresh_preserves_cache(akh, /refresh incomplete: could not parse members of github team testorg\/testteam/)
    end
  end

  it "marks malformed GitLab roster JSON incomplete" do
    with_mock_upstream do |akh|
      akh.gitlab_groups = ["testgroup"]
      File.write(akh.dir / "gitlab/group-page1.json", "[{}]")

      expect_incomplete_refresh_preserves_cache(akh, /refresh incomplete: could not parse members of gitlab group testgroup/)
    end
  end

  it "marks malformed GitLab key JSON incomplete" do
    with_mock_upstream do |akh|
      akh.gitlab_users = ["dave"]
      File.write(akh.dir / "gitlab/82-keys.json", "[{}]")

      expect_incomplete_refresh_preserves_cache(akh, /refresh incomplete: could not parse keys for gitlab user dave/)
    end
  end
end
