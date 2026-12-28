# frozen_string_literal: true

require "test_helper"
require "tmpdir"
require "fileutils"

class Watchcat::KindTest < Minitest::Test
  def setup
    @tmpdir = Dir.mktmpdir("watchcat")
    sleep 0.2
  end

  def teardown
    FileUtils.remove_entry_secure(@tmpdir)
  end

  def test_remove_file
    file = FileUtils.touch(File.join(@tmpdir, "a.txt"))

    events = []
    sleep 0.2
    @watchcat = Watchcat.watch(@tmpdir, recursive: false) { |e| events << e }
    sleep 0.2
    FileUtils.remove(file)
    sleep 0.2

    if kqueue?
      # With `recursive: false`, kqueue watches only the directory itself, so
      # the removal is only reported as a change to the directory.
      assert_equal 1, events.count, inspect_events(events)
      assert_directory_changes(events)
      return
    end

    events = without_replayed_create(events) if mac_os?
    assert_equal 1, events.count, inspect_events(events)
    event = events.last
    assert event.kind.remove?
    unless windows?
      assert event.kind.remove.file?
      refute event.kind.remove.folder?
    end
  end

  def test_remove_directory
    dir = File.join(@tmpdir, "dir")
    Dir.mkdir(dir)

    events = []
    sleep 0.2
    @watchcat = Watchcat.watch(@tmpdir, recursive: false) { |e| events << e }
    sleep 0.2
    FileUtils.remove_dir(dir)
    sleep 0.2

    if kqueue?
      # See `test_remove_file`. Removing `dir` also changes the link count of
      # `@tmpdir`, which is a second event.
      assert_equal 2, events.count, inspect_events(events)
      assert_directory_changes(events)
      return
    elsif mac_os?
      events = without_replayed_create(events)
      assert_equal 1, events.count, inspect_events(events)
    elsif windows?
      assert_equal 1, events.count, inspect_events(events)
    else
      assert_equal 2, events.count, inspect_events(events)
    end
    event = events.last
    assert event.kind.remove?
    unless windows?
      refute event.kind.remove.file?
      assert event.kind.remove.folder?
    end
  end

  def test_create_file
    events = []
    @watchcat = Watchcat.watch(@tmpdir, recursive: false) { |e| events << e }
    sleep 0.2
    FileUtils.touch(File.join(@tmpdir, "a.txt"))
    sleep 0.2

    if kqueue?
      # See `test_remove_file`.
      assert_equal 1, events.count, inspect_events(events)
      assert_directory_changes(events)
      return
    elsif mac_os? || windows?
      assert_equal 1, events.count, inspect_events(events)
    else
      assert_equal 3, events.count, inspect_events(events)
    end
    event = events.first
    assert event.kind.create?

    unless windows?
      assert event.kind.create.file?
      refute event.kind.create.folder?
    end
  end

  def test_create_file_with_debonuce
    events = []
    @watchcat = Watchcat.watch(@tmpdir, recursive: false, debounce: 300) { |e| events << e }
    sleep 0.2
    3.times { FileUtils.touch(File.join(@tmpdir, "a.txt")) }
    sleep 1

    assert_equal 1, events.count, inspect_events(events)
  end

  def test_create_directory
    events = []
    @watchcat = Watchcat.watch(@tmpdir, recursive: false) { |e| events << e }
    sleep 0.2
    dir = File.join(@tmpdir, "dir")
    Dir.mkdir(dir)
    sleep 0.2

    if kqueue?
      # See `test_remove_directory`.
      assert_equal 2, events.count, inspect_events(events)
      assert_directory_changes(events)
      return
    end

    assert_equal 1, events.count, inspect_events(events)
    event = events.first
    assert event.kind.create?
    unless windows?
      refute event.kind.create.file?
      assert event.kind.create.folder?
    end
  end

  def test_create_directory_with_debounce
    events = []
    @watchcat = Watchcat.watch(@tmpdir, recursive: false, debounce: 100) { |e| events << e }
    sleep 0.2
    dir = File.join(@tmpdir, "dir")
    Dir.mkdir(dir)
    sleep 1

    assert_equal 1, events.count, inspect_events(events)
    if kqueue?
      # See `test_remove_file`.
      assert_directory_changes(events)
      return
    end

    event = events.first
    assert event.kind.create?
    unless windows?
      refute event.kind.create.file?
      assert event.kind.create.folder?
    end
  end

  def test_mv_file
    file = FileUtils.touch(File.join(@tmpdir, "a.txt"))[0]
    new_file = File.join(@tmpdir, "b.txt")

    events = []
    sleep 0.2
    @watchcat = Watchcat.watch(@tmpdir, recursive: false) { |e| events << e }
    sleep 0.2
    File.rename(file, new_file)
    sleep 0.2

    if kqueue?
      # See `test_remove_file`.
      assert_equal 1, events.count, inspect_events(events)
      assert_directory_changes(events)
    elsif mac_os?
      events = without_replayed_create(events)
      assert_equal 2, events.count, inspect_events(events)
      assert events[0].kind.modify?
      assert events[0].kind.modify.rename?
      assert_equal File.basename(file), File.basename(events[0].paths[0])
      assert events[1].kind.modify?
      assert events[1].kind.modify.rename?
      assert_equal File.basename(new_file), File.basename(events[1].paths[0])
    elsif windows?
      assert_equal 2, events.count, inspect_events(events)
      assert events[0].kind.modify?
      assert events[0].kind.modify.from?
      assert_equal file, events[0].paths.first.to_s.gsub("\\", "/")
      assert events[1].kind.modify?
      assert events[1].kind.modify.to?
      assert_equal new_file, events[1].paths.first.to_s.gsub("\\", "/")
    else
      assert_equal 3, events.count, inspect_events(events)
      assert events[0].kind.modify?
      assert events[0].kind.modify.from?
      assert_equal [file], events[0].paths
      assert events[1].kind.modify?
      assert events[1].kind.modify.to?
      assert_equal [new_file], events[1].paths
      assert events[2].kind.modify?
      assert events[2].kind.modify.both?
      assert_equal [file, new_file], events[2].paths
    end
  end

  def test_mv_file_src_dest_path
    file = FileUtils.touch(File.join(@tmpdir, "a.txt"))[0]
    new_file = File.join(@tmpdir, "b.txt")

    events = []
    sleep 0.2
    @watchcat = Watchcat.watch(@tmpdir, recursive: false) { |e| events << e }
    sleep 0.2
    File.rename(file, new_file)
    sleep 0.2

    if kqueue?
      # See `test_mv_file`.
      assert_equal 1, events.count, inspect_events(events)
      assert_nil events[0].src_path
      assert_nil events[0].dest_path
    elsif mac_os?
      events = without_replayed_create(events)
      assert_equal 2, events.count, inspect_events(events)
      assert_nil events[0].src_path
      assert_nil events[0].dest_path
      assert_nil events[1].src_path
      assert_nil events[1].dest_path
    elsif windows?
      assert_equal 2, events.count, inspect_events(events)
      assert_equal file, events[0].src_path.to_s.gsub("\\", "/")
      assert_nil events[0].dest_path
      assert_nil events[1].src_path
      assert_equal new_file, events[1].dest_path.to_s.gsub("\\", "/")
    else
      assert_equal 3, events.count, inspect_events(events)
      assert_equal file, events[0].src_path
      assert_nil events[0].dest_path
      assert_nil events[1].src_path
      assert_equal new_file, events[1].dest_path
      assert_equal file, events[2].src_path
      assert_equal new_file, events[2].dest_path
    end
  end

  def test_write_to_file
    file = FileUtils.touch(File.join(@tmpdir, "a.txt"))[0]

    events = []
    sleep 0.2
    @watchcat = Watchcat.watch(@tmpdir, recursive: false) { |e| events << e }
    sleep 0.2
    system("echo 'a' >> #{file}", exception: true)
    sleep 0.2

    if kqueue?
      # With `recursive: false`, kqueue watches only the directory itself, not
      # the files in it, so writes to an existing file aren't reported.
      assert_empty events, inspect_events(events)
    elsif mac_os?
      events = without_replayed_create(events)
      assert_equal 1, events.count, inspect_events(events)
      assert events[0].kind.modify?
      assert events[0].kind.modify.data_change?
      assert events[0].kind.modify.data_change.content?
    elsif windows?
      assert_equal 1, events.count, inspect_events(events)
      assert events[0].kind.modify?
    else
      assert_equal 3, events.count, inspect_events(events)
      assert events[0].kind.access?
      assert events[0].kind.access.open?
      refute events[0].kind.access.write_mode?
      assert events[1].kind.modify?
      assert events[1].kind.modify.data_change?
      assert events[2].kind.access?
      assert events[2].kind.access.close?
      assert events[2].kind.access.write_mode?
    end
  end

  def test_chmod_file
    skip if windows?

    file = FileUtils.touch(File.join(@tmpdir, "a.txt"))[0]

    events = []
    sleep 0.2
    @watchcat = Watchcat.watch(@tmpdir, recursive: false) { |e| events << e }
    sleep 0.2
    FileUtils.chmod(0644, file)
    sleep 0.2

    if kqueue?
      # See `test_write_to_file`.
      assert_empty events, inspect_events(events)
      return
    end

    events = without_replayed_create(events) if mac_os?
    assert_equal 1, events.count, inspect_events(events)
    event = events.last
    assert event.kind.modify?
    assert event.kind.modify.metadata?
    assert event.kind.modify.ownership? unless RUBY_PLATFORM.match?("linux")
  end

  def test_directory_predicate_for_create_events
    # See `test_remove_file`: kqueue reports no create events here.
    skip if kqueue?

    events = []
    @watchcat = Watchcat.watch(@tmpdir, recursive: false) { |e| events << e }
    sleep 0.2
    FileUtils.touch(File.join(@tmpdir, "a.txt"))
    Dir.mkdir(File.join(@tmpdir, "dir"))
    sleep 0.2

    file_event = events.find { |e| e.kind.create? && e.kind.create.file? }
    dir_event = events.find { |e| e.kind.create? && e.kind.create.folder? }

    unless windows?
      refute file_event.directory?, inspect_events(events)
      assert dir_event.directory?, inspect_events(events)

      assert_nil file_event.src_path
      assert_nil file_event.dest_path
    end
  end

  def test_metadata_permissions_kind
    event = Watchcat::Event.new(["modify", "metadata", "permissions"], ["/tmp/x"], "Modify(Metadata(Permissions))")

    assert event.kind.modify.metadata?
    assert event.kind.modify.metadata.permission?
    assert event.kind.modify.permission?
  end

  def test_event_without_paths
    event = Watchcat::Event.new([], [], "Other")

    assert event.kind.any?
    refute event.kind.any.file?
    refute event.kind.any.folder?
    refute event.directory?
  end

  def test_access_execute_mode
    event = Watchcat::Event.new(["access", "open", "execute"], ["/tmp/x"], "Access(Open(Execute))")

    assert event.kind.access?
    assert event.kind.access.open?
    assert event.kind.access.execute_mode?
    refute event.kind.access.read_mode?
    refute event.kind.access.write_mode?
  end

  private

  # FSEvents can report the creation of an entry made just before the watch
  # started, as a `Create` event ahead of the change under test. Whether it
  # does depends on timing.
  def without_replayed_create(events)
    events.first&.kind&.create? ? events.drop(1) : events
  end

  def assert_directory_changes(events)
    events.each do |event|
      assert event.kind.modify?, inspect_events(events)
      assert_equal [File.basename(@tmpdir)], event.paths.map { |path| File.basename(path) }
    end
  end
end
