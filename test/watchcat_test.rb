# frozen_string_literal: true

require "test_helper"
require "tmpdir"
require "fileutils"
require "timeout"

class WatchcatTest < Minitest::Test
  def setup
    @tmpdir = Dir.mktmpdir("watchcat")
    sleep 0.2
  end

  def teardown
    @watchcat.stop if @watchcat
    FileUtils.remove_entry_secure(@tmpdir)
  end

  def test_backend
    if mac_os?
      assert_includes %w[fsevent kqueue], Watchcat.backend
    elsif windows?
      assert_equal "ReadDirectoryChanges", Watchcat.backend
    else
      assert_equal "inotify", Watchcat.backend
    end
  end

  def test_watch_without_block_or_handler_raises_argument_error
    assert_raises(ArgumentError) { Watchcat.watch(@tmpdir) }
  end

  def test_watch_directory_without_recursive
    # notify's kqueue backend watches directories created after the watch
    # started recursively, even with `recursive: false`.
    skip if kqueue?

    events = []
    @watchcat = Watchcat.watch(@tmpdir, recursive: false) { |e| events << e }

    sleep 0.2
    FileUtils.touch(File.join(@tmpdir, "a.txt"))
    sleep 0.3
    FileUtils.touch(File.join(@tmpdir, "b.txt"))
    sleep 0.3
    sub_dir = FileUtils.mkdir(File.join(@tmpdir, "c"))
    sleep 0.3
    FileUtils.touch(File.join(sub_dir, "d.txt"))
    sleep 0.3

    if mac_os?
      refute_equal 0, events.count, inspect_events(events)
    elsif windows?
      assert_equal 3, events.count, inspect_events(events)
    else
      assert_equal 7, events.count, inspect_events(events)
    end

    events.each do |event|
      event.paths.each { |path| refute_equal "d.txt", File.basename(path) }
    end
  end

  def test_watch_directory_with_recursive
    events = []
    @watchcat = Watchcat.watch(@tmpdir, recursive: true) { |e| events << e }

    sleep 0.2
    FileUtils.touch(File.join(@tmpdir, "a.txt"))
    sleep 0.2
    FileUtils.touch(File.join(@tmpdir, "b.txt"))
    sleep 0.2
    sub_dir = FileUtils.mkdir(File.join(@tmpdir, "c"))
    sleep 0.2
    FileUtils.touch(File.join(sub_dir, "d.txt"))
    sleep 0.2

    if kqueue?
      # Creating `c` also changes the link count of `@tmpdir`.
      assert_equal 5, events.count, inspect_events(events)
    elsif mac_os? || windows?
      assert_equal 4, events.count, inspect_events(events)
    else
      # notify opens `c` while adding it to the recursive watch, which is
      # reported as two `Access(Open)` events on it.
      assert_equal 13, events.count, inspect_events(events)
    end
  end

  def test_watch_directory_with_recursive_and_debonuce
    events = []
    @watchcat = Watchcat.watch(@tmpdir, recursive: true, debounce: 200) { |e| events << e }

    FileUtils.touch(File.join(@tmpdir, "a.txt"))
    sub_dir = FileUtils.mkdir(File.join(@tmpdir, "c"))
    FileUtils.touch(File.join(sub_dir, "d.txt"))

    sleep 1
    events.clear
    3.times { FileUtils.touch(File.join(@tmpdir, "a.txt")) }
    3.times { FileUtils.touch(File.join(sub_dir, "d.txt")) }
    sleep 1

    assert_equal 2, events.count, inspect_events(events)
  end

  def test_stop_cancels_pending_debounced_events
    events = []
    @watchcat = Watchcat.watch(@tmpdir, recursive: true, debounce: 1000) { |e| events << e }
    debouncer = @watchcat.instance_variable_get(:@debouncer)

    sleep 0.2
    FileUtils.touch(File.join(@tmpdir, "a.txt"))
    sleep 0.3

    assert_operator debouncer.pending_count, :>, 0
    @watchcat.stop
    assert_equal 0, debouncer.pending_count

    sleep 1.3
    assert_empty events, inspect_events(events)
  end


  def test_keeps_watching_when_callback_raises
    events = []
    raised = false
    _, err = capture_io do
      @watchcat = Watchcat.watch(@tmpdir) do |e|
        unless raised
          raised = true
          raise "boom from callback"
        end
        events << e
      end
      sleep 0.2

      FileUtils.touch(File.join(@tmpdir, "a.txt"))
      sleep 1
      FileUtils.touch(File.join(@tmpdir, "b.txt"))
      sleep 1
    end

    assert raised
    assert_includes err, "boom from callback"
    assert @watchcat.alive?
    assert events.any? { |e| e.paths.any? { |p| p.end_with?("b.txt") } }, inspect_events(events)
  end

  def test_keeps_watching_when_debounced_callback_raises
    events = []
    raised = false
    _, err = capture_io do
      @watchcat = Watchcat.watch(@tmpdir, debounce: 100) do |e|
        unless raised
          raised = true
          raise "boom from debounced callback"
        end
        events << e
      end
      sleep 0.2

      FileUtils.touch(File.join(@tmpdir, "a.txt"))
      sleep 1
      FileUtils.touch(File.join(@tmpdir, "b.txt"))
      sleep 1
    end

    assert raised
    assert_includes err, "boom from debounced callback"
    assert @watchcat.alive?
    assert events.any? { |e| e.paths.any? { |p| p.end_with?("b.txt") } }, inspect_events(events)
  end

  def test_callback_error_is_sent_to_configured_logger
    fake = FakeLogger.new
    original = Watchcat.logger
    Watchcat.logger = fake
    raised = false

    @watchcat = Watchcat.watch(@tmpdir) do |_e|
      raised = true
      raise "boom for logger"
    end
    sleep 0.2
    FileUtils.touch(File.join(@tmpdir, "a.txt"))
    sleep 1

    assert raised
    assert fake.errors.any? { |m| m.include?("boom for logger") }, fake.errors.inspect
  ensure
    Watchcat.logger = original
  end

  def test_notify_error_is_logged_and_watching_continues
    skip if windows? || Process.uid.zero?

    fake = FakeLogger.new
    original = Watchcat.logger
    Watchcat.logger = fake
    locked = File.join(@tmpdir, "locked")
    Dir.mkdir(locked)
    File.chmod(0o000, locked)
    events = []

    @watchcat = Watchcat.watch(@tmpdir, force_polling: true, poll_interval: 100, recursive: true) { |e| events << e }
    sleep 0.5
    FileUtils.touch(File.join(@tmpdir, "after.txt"))
    sleep 0.5

    assert @watchcat.alive?
    assert_equal 1, fake.errors.count { |m| m.start_with?("watchcat:") }, fake.errors.inspect
    assert events.any? { |e| e.paths.any? { |p| p.end_with?("after.txt") } }, inspect_events(events)
  ensure
    File.chmod(0o755, locked) if locked && File.exist?(locked)
    Watchcat.logger = original if original
  end

  def test_stderr_logger_writes_message_to_current_stderr
    logger = Watchcat::StderrLogger.new
    _, err = capture_io { logger.error("msg error") }
    assert_equal "msg error\n", err
  end

  def test_watch_file
    skip unless RUBY_PLATFORM.match?("linux")

    file = FileUtils.touch(File.join(@tmpdir, "a.txt"))
    events = []
    @watchcat = Watchcat.watch(file) { |e| events << e }

    sleep 0.2
    FileUtils.touch(File.join(@tmpdir, "a.txt"))
    sleep 0.2
    FileUtils.touch(File.join(@tmpdir, "b.txt"))

    sleep 0.2
    assert_equal 1, events.count, inspect_events(events)
  end

  def test_watch_directory_with_force_polling
    skip if mac_os? || windows?

    events = []
    @watchcat = Watchcat.watch(@tmpdir, force_polling: true) { |e| events << e }
    pid = Process.pid
    sleep 0.2
    inotify_count = `cat /proc/#{pid}/fdinfo/* | grep inotify | wc -l`.to_i

    assert_equal 0, inotify_count

    FileUtils.touch(File.join(@tmpdir, "a.txt"))
    sleep 0.5
    refute_equal 0, events.count
  end

  def test_watch_directory_with_poll_interval
    skip unless RUBY_PLATFORM.match?("linux")

    events = []
    @watchcat =
      Watchcat.watch(@tmpdir, force_polling: true, poll_interval: 1000) do |e|
        events << e
      end
    pid = Process.pid
    sleep 0.2
    inotify_count = `cat /proc/#{pid}/fdinfo/* | grep inotify | wc -l`.to_i

    assert_equal 0, inotify_count

    FileUtils.touch(File.join(@tmpdir, "a.txt"))
    sleep 0.2
    assert_equal 0, events.count
    sleep 1
    refute_equal 0, events.count
  end

  def test_match_event
    skip unless RUBY_PLATFORM.match?("linux")

    events = []
    @watchcat = Watchcat.watch(@tmpdir) do |e|
      case e
      in event: "create", paths: ["#{File.join(@tmpdir, "a.txt")}"]
        events << e
      else
        # Do nothing.
      end
    end

    sleep 0.2
    FileUtils.touch(File.join(@tmpdir, "a.txt"))
    sleep 0.2
    FileUtils.touch(File.join(@tmpdir, "b.txt"))

    sleep 0.2
    assert_equal 1, events.count, inspect_events(events)
  end

  def test_watch_with_ignore_remove
    events = []
    @watchcat = Watchcat.watch(@tmpdir, recursive: true, filters: {ignore_remove: true}) { |e| events << e }

    sleep 0.2
    FileUtils.touch(File.join(@tmpdir, "a.txt"))
    sleep 0.2
    FileUtils.touch(File.join(@tmpdir, "b.txt"))
    sleep 0.2
    sub_dir = FileUtils.mkdir(File.join(@tmpdir, "c"))[0]
    sleep 0.2
    FileUtils.touch(File.join(sub_dir, "d.txt"))
    sleep 0.2
    FileUtils.remove_file(File.join(sub_dir, "d.txt"))
    sleep 0.2
    FileUtils.remove_dir(sub_dir)
    sleep 0.2

    if kqueue?
      assert_equal 10, events.count, inspect_events(events)
    elsif mac_os?
      assert_equal 6, events.count, inspect_events(events)
    elsif windows?
      assert_equal 5, events.count, inspect_events(events)
    else
      # See `test_watch_directory_with_recursive`.
      assert_equal 15, events.count, inspect_events(events)
    end
  end

  def test_watch_with_ignore_access
    events = []
    @watchcat = Watchcat.watch(
      @tmpdir,
      recursive: true,
      filters: {ignore_access: true}
    ) { |e| events << e }

    sleep 0.2
    FileUtils.touch(File.join(@tmpdir, "a.txt"))
    sleep 0.2
    before_read = events.count

    File.open(File.join(@tmpdir, "a.txt"), "r") { |f| f.read }
    sleep 0.2

    assert_equal before_read, events.count,
                 "a read produced an event even with ignore_access: #{inspect_events(events)}"

    FileUtils.touch(File.join(@tmpdir, "b.txt"))
    sleep 0.2

    refute_equal before_read, events.count,
                 "the watcher stopped reporting events entirely, not just filtering reads"

    # No access events should be present
    events.each do |event|
      refute event.kind.access?, "Access event was not filtered: #{event.kind.inspect}"
    end
  end

  def test_watch_with_ignore_access_on_a_preexisting_file_in_a_subdirectory
    watched = File.join(@tmpdir, "parent", "child")
    FileUtils.mkdir_p(watched)
    target = File.join(watched, "existing.rb")
    File.write(target, "X = 1\n")

    events = []
    @watchcat = Watchcat.watch(
      watched,
      recursive: true,
      filters: {ignore_access: true}
    ) { |e| events << e }

    sleep 0.3
    before_read = events.count

    File.read(target)
    Dir.children(watched)
    sleep 0.5

    assert_equal before_read, events.count,
                 "a read/listing produced an event even with ignore_access: #{inspect_events(events)}"

    FileUtils.touch(File.join(watched, "new_file.rb"))
    sleep 0.3

    refute_equal before_read, events.count,
                 "the watcher stopped reporting events entirely, not just filtering reads"
  end

  def test_watch_with_ignore_create
    events = []
    @watchcat = Watchcat.watch(
      @tmpdir,
      recursive: true,
      filters: {ignore_create: true}
    ) { |e| events << e }

    sleep 0.2
    FileUtils.touch(File.join(@tmpdir, "a.txt"))
    sleep 0.2
    FileUtils.touch(File.join(@tmpdir, "b.txt"))
    sleep 0.2

    # No create events should be present
    events.each do |event|
      refute event.kind.create?, "Create event was not filtered: #{event.kind.inspect}"
    end
  end

  def test_watch_with_ignore_modify
    events = []
    @watchcat = Watchcat.watch(
      @tmpdir,
      recursive: true,
      filters: {ignore_modify: true}
    ) { |e| events << e }

    sleep 0.2
    FileUtils.touch(File.join(@tmpdir, "a.txt"))
    sleep 0.2
    FileUtils.touch(File.join(@tmpdir, "b.txt"))
    sleep 0.2
    File.open(File.join(@tmpdir, "a.txt"), "w") { |f| f.puts "update" }
    sleep 0.2

    # No modify events should be present
    events.each do |event|
      refute event.kind.modify?, "Modify event was not filtered: #{event.kind.inspect}"
    end
  end

  def test_watch_symlink_file
    skip if windows?

    target_file = File.join(@tmpdir, "target.txt")
    FileUtils.touch(target_file)

    symlink_file = File.join(@tmpdir, "link_to_file.txt")
    File.symlink(target_file, symlink_file)

    events = []
    @watchcat = Watchcat.watch(@tmpdir, recursive: true) { |e| events << e }

    sleep 0.2
    # Modify the target file through the symlink
    File.open(symlink_file, "w") { |f| f.puts "modified via symlink" }
    sleep 0.3

    # Should detect events on both the symlink and potentially the target
    refute_equal 0, events.count, inspect_events(events)

    # At least one event should involve the symlink path
    symlink_events = events.select do |event|
      event.paths.any? { |path| path.include?("target.txt") }
    end
    refute_empty symlink_events, "No events detected for symlink file"
  end

  def test_watch_symlink_directory
    skip if windows?

    target_dir = File.join(@tmpdir, "target_dir")
    FileUtils.mkdir(target_dir)
    target_file = File.join(target_dir, "file.txt")
    FileUtils.touch(target_file)

    symlink_dir = File.join(@tmpdir, "link_to_dir")
    File.symlink(target_dir, symlink_dir)

    events = []
    @watchcat = Watchcat.watch(@tmpdir, recursive: true) { |e| events << e }

    sleep 0.2
    # Create a new file in the target directory through the symlink
    new_file = File.join(symlink_dir, "new_file.txt")
    FileUtils.touch(new_file)
    sleep 0.3

    refute_equal 0, events.count, inspect_events(events)

    # Should detect events related to the symlinked directory
    symlink_events = events.select do |event|
      event.paths.any? { |path| path.include?("link_to_dir") || path.include?("new_file.txt") }
    end
    refute_empty symlink_events, "No events detected for symlinked directory operations"
  end

  def test_watch_broken_symlink
    # kqueue opens every entry while setting up a recursive watch, and a broken
    # symlink makes that fail, so the watch itself fails.
    skip if windows? || kqueue?

    # Create a symlink to a non-existent file
    broken_symlink = File.join(@tmpdir, "broken_link.txt")
    File.symlink("/non/existent/path", broken_symlink)

    events = []
    @watchcat = Watchcat.watch(@tmpdir, recursive: true) { |e| events << e }

    sleep 0.2
    FileUtils.rm(broken_symlink)
    sleep 0.3

    refute_equal 0, events.count, inspect_events(events)

    broken_link_events = events.select do |event|
      event.paths.any? { |path| path.include?("broken_link.txt") }
    end
    refute_empty broken_link_events, "No events detected for broken symlink"
  end

  def test_watch_symlink_creation_and_deletion
    skip if windows?

    target_file = File.join(@tmpdir, "target.txt")
    FileUtils.touch(target_file)

    events = []
    @watchcat = Watchcat.watch(@tmpdir, recursive: true) { |e| events << e }

    sleep 0.2
    events.clear # Clear any initial events

    symlink_file = File.join(@tmpdir, "dynamic_link.txt")
    File.symlink(target_file, symlink_file)
    sleep 0.3

    FileUtils.rm(symlink_file)
    sleep 0.3

    refute_equal 0, events.count, inspect_events(events)

    # Should have events for both creation and deletion
    create_events = events.select { |e| e.kind.create? }
    remove_events = events.select { |e| e.kind.remove? }

    if mac_os?
      # macOS might handle symlink events differently
      refute_equal 0, events.count, "Expected some events on macOS"
    else
      refute_empty create_events, "No create events detected for symlink"
      refute_empty remove_events, "No remove events detected for symlink"
    end
  end

  def test_watch_symlink_target_modification
    skip if windows?

    target_file = File.join(@tmpdir, "target.txt")
    FileUtils.touch(target_file)

    symlink_file = File.join(@tmpdir, "link.txt")
    File.symlink(target_file, symlink_file)

    events = []
    @watchcat = Watchcat.watch(@tmpdir, recursive: true) { |e| events << e }

    sleep 0.2
    events.clear # Clear any initial events

    # Modify the target file directly (not through symlink)
    File.open(target_file, "w") { |f| f.puts "modified directly" }
    sleep 0.3

    refute_equal 0, events.count, inspect_events(events)

    # Should detect modification of the target file
    target_events = events.select do |event|
      event.paths.any? { |path| path.include?("target.txt") }
    end
    refute_empty target_events, "No events detected for target file modification"
  end

  def test_watch_with_patterns
    events = []
    @watchcat = Watchcat.watch(@tmpdir, recursive: true, patterns: ["*.txt"]) { |e| events << e }

    sleep 0.2
    FileUtils.touch(File.join(@tmpdir, "a.txt"))
    sleep 0.3
    FileUtils.touch(File.join(@tmpdir, "b.rb"))
    sleep 0.3

    refute_equal 0, events.count, inspect_events(events)

    events.each do |event|
      event.paths.each { |path| assert_equal ".txt", File.extname(path), inspect_events(events) }
    end
  end

  def test_watch_with_ignore_patterns
    events = []
    @watchcat = Watchcat.watch(@tmpdir, recursive: true, ignore_patterns: ["*.log"]) { |e| events << e }

    sleep 0.2
    FileUtils.touch(File.join(@tmpdir, "a.txt"))
    sleep 0.3
    FileUtils.touch(File.join(@tmpdir, "b.log"))
    sleep 0.3

    refute_equal 0, events.count, inspect_events(events)

    events.each do |event|
      event.paths.each { |path| refute_equal ".log", File.extname(path), inspect_events(events) }
    end
  end

  def test_watch_with_ignore_directories
    events = []
    @watchcat = Watchcat.watch(@tmpdir, recursive: true, ignore_directories: true) { |e| events << e }

    sleep 0.2
    FileUtils.mkdir(File.join(@tmpdir, "sub_dir"))
    sleep 0.3
    FileUtils.touch(File.join(@tmpdir, "a.txt"))
    sleep 0.3

    refute_equal 0, events.count, inspect_events(events)

    events.each do |event|
      refute event.directory?, "Directory event was not filtered: #{event.paths}"
    end
  end

  def test_a_forked_child_exiting_does_not_stop_the_parents_watcher
    # fork(2) without a following exec() is only async-signal-safe. On macOS the
    # watcher relies on FSEvents/CoreFoundation, which are not fork-safe, so the
    # child can crash (e.g. SIGTRAP from libdispatch) for reasons unrelated to
    # `Watchcat::Executor`. Linux's inotify backend has no such restriction.
    skip if windows? || mac_os?

    events = []
    @watchcat = Watchcat.watch(@tmpdir, recursive: true) { |e| events << e }
    sleep 0.2

    # The child starts no watcher of its own but inherits the at_exit hook. The
    # timeout is what turns a regression into a failure rather than a hang.
    pid = fork { exit 0 }
    status = nil
    begin
      Timeout.timeout(5) { _, status = Process.wait2(pid) }
    rescue Timeout::Error
      flunk "forked child did not exit within 5 seconds"
    end
    assert status.exited?, "child did not exit normally: #{status.inspect}"
    assert_equal 0, status.exitstatus

    events.clear
    FileUtils.touch(File.join(@tmpdir, "a.txt"))
    sleep 0.3

    refute_equal 0, events.count, inspect_events(events)
  end

  def test_alive_reflects_watch_thread_state
    @watchcat = Watchcat.watch(@tmpdir, recursive: true) { |_e| }
    sleep 0.2

    assert @watchcat.alive?

    @watchcat.stop

    refute @watchcat.alive?
  end

  def test_stop_is_idempotent
    @watchcat = Watchcat.watch(@tmpdir, recursive: true) { |_e| }
    sleep 0.2

    @watchcat.stop
    @watchcat.stop
  end

  def test_stop_in_a_forked_child_leaves_the_watcher_usable
    skip if windows?

    events = []
    @watchcat = Watchcat.watch(@tmpdir, recursive: true) { |e| events << e }
    sleep 0.2

    pid = fork do
      @watchcat.stop
      # exit (rather than exit!) would also run the at_exit-registered `stop`
      # and the rest of Ruby's normal VM shutdown (GC, finalizers, ...). On
      # macOS the watcher uses FSEvents/CoreFoundation, which -- like the rest
      # of libdispatch -- is only safe to use in a fork(2) child up until the
      # next exec(3); touching it afterwards can abort the process. exit!
      # skips that shutdown machinery and calls _exit(2) directly.
      Process.exit!(true)
    end
    status = nil
    begin
      Timeout.timeout(5) { _, status = Process.wait2(pid) }
    rescue Timeout::Error
      flunk "forked child did not exit within 5 seconds"
    end
    assert status.exited?, "child did not exit normally: #{status.inspect}"
    assert_equal 0, status.exitstatus

    events.clear
    FileUtils.touch(File.join(@tmpdir, "a.txt"))
    sleep 0.3

    refute_equal 0, events.count, inspect_events(events)
  end
end
