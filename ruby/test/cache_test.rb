# frozen_string_literal: true

require_relative "test_helper"
require "tmpdir"

# The store keeps cached response bodies private to the user the process runs
# as, as Go's (go/pkg/fizzy/cache.go) and Rust's (rust/fizzy-sdk/src/cache.rs)
# keep theirs: the directory 0700, every entry 0600 from its creation.
class FizzyCacheTest < Minitest::Test
  URL = "https://fizzy.do/1/boards/7"

  def setup
    skip "POSIX file modes" if Gem.win_platform?
    @root = Dir.mktmpdir("fizzy-cache")
  end

  def teardown
    FileUtils.rm_rf(@root) if @root
  end

  def mode(path) = File.stat(path).mode & 0o777

  def entries(dir) = Dir.glob(File.join(dir, "*.json"))

  def test_creates_a_missing_directory_and_its_parents_private
    dir = File.join(@root, "home", ".cache", "fizzy")
    Fizzy::Cache.new(dir: dir)

    assert_equal 0o700, mode(dir)
    assert_equal 0o700, mode(File.join(@root, "home", ".cache"))
  end

  def test_creates_a_private_directory_under_a_permissive_umask
    dir = File.join(@root, "fizzy")
    previous = File.umask(0o000)
    begin
      Fizzy::Cache.new(dir: dir)
    ensure
      File.umask(previous)
    end

    assert_equal 0o700, mode(dir)
  end

  def test_tightens_an_existing_directory_the_process_owns
    dir = File.join(@root, "fizzy")
    Dir.mkdir(dir)
    File.chmod(0o755, dir)

    Fizzy::Cache.new(dir: dir)

    assert_equal 0o700, mode(dir)
  end

  def test_tightening_keeps_the_owners_own_bits
    dir = File.join(@root, "fizzy")
    Dir.mkdir(dir)
    File.chmod(0o555, dir)

    Fizzy::Cache.new(dir: dir)

    assert_equal 0o500, mode(dir)
  ensure
    File.chmod(0o700, dir) if dir && File.directory?(dir)
  end

  def test_writes_each_entry_private
    dir = File.join(@root, "fizzy")
    cache = Fizzy::Cache.new(dir: dir)

    assert cache.store(URL, etag: '"v1"', body: "{}", identity: { "Authorization" => "Bearer t" })

    written = entries(dir)
    assert_equal 1, written.length
    assert_equal 0o600, mode(written.first)
  end

  def test_writes_an_entry_private_under_a_permissive_umask
    dir = File.join(@root, "fizzy")
    cache = Fizzy::Cache.new(dir: dir)
    previous = File.umask(0o000)
    begin
      cache.store(URL, etag: '"v1"', body: "{}")
    ensure
      File.umask(previous)
    end

    assert_equal [ 0o600 ], entries(dir).map { |path| mode(path) }
  end

  def test_a_replacing_write_stays_private
    dir = File.join(@root, "fizzy")
    cache = Fizzy::Cache.new(dir: dir)
    cache.store(URL, etag: '"v1"', body: "{}")

    assert cache.store(URL, etag: '"v2"', body: "[]")

    assert_equal [ 0o600 ], entries(dir).map { |path| mode(path) }
    assert_equal "[]", cache.get(URL)
  end

  # Private from creation, not chmod-ed after a write: the temporary file's
  # mode is read before the store writes a byte to it.
  def test_an_entry_is_private_before_its_first_byte
    dir = File.join(@root, "fizzy")
    cache = Fizzy::Cache.new(dir: dir)
    modes = []
    original = File.method(:open)
    File.define_singleton_method(:open) do |path, *args, &block|
      if path.to_s.end_with?(".tmp")
        original.call(path, *args) do |file|
          modes << [ File.stat(path).mode & 0o777, file.size ]
          block.call(file)
        end
      else
        original.call(path, *args, &block)
      end
    end
    previous = File.umask(0o000)
    begin
      cache.store(URL, etag: '"v1"', body: "{}")
    ensure
      File.umask(previous)
      File.define_singleton_method(:open, original)
    end

    assert_equal [ [ 0o600, 0 ] ], modes
  end

  def test_leaves_no_temporary_file_behind
    dir = File.join(@root, "fizzy")
    cache = Fizzy::Cache.new(dir: dir)
    cache.store(URL, etag: '"v1"', body: "{}")

    assert_equal [], Dir.glob(File.join(dir, "*.tmp"))
  end
end
