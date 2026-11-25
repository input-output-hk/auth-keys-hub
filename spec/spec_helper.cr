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
