# frozen_string_literal: true

require "digest"
require "find"
require "json"
require "pathname"
require "securerandom"
require "time"

module DuplicateAdjudicator
  class StorageOperations
    class Error < StandardError
      attr_reader :backup_id, :linked

      def initialize(message, backup_id: nil, linked: false)
        super(message)
        @backup_id = backup_id
        @linked = linked
      end
    end

    DEFAULT_ROOT = "/mnt/3DPrints/duplicates"
    ID = /\A[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\z/
    # A copy of every restore record, so listing them does not open each record on a slow mount.
    INDEX = ".manydupes-index.json"
    READ_FILE = File::RDONLY | File::NOFOLLOW | File::NONBLOCK

    Plan = Struct.new(:pair, :source, :target, :fingerprint, :batch_fingerprint)
    IndependentPlan = Struct.new(:source, :target, :fingerprint, :stat)

    # How long to wait for another disk operation to finish.
    LOCK_SECONDS = 5

    # Reading many small files on a network share is mostly waiting, so several are read at once.
    READERS = 8
    # Records read from the share that could not be added to the index yet, because another operation held
    # the lock. Later listings in this process start from these. An index entry always comes first.
    UNLISTED_LIFETIME = 300
    @unlisted = {}
    @unlisted_lock = Mutex.new

    class << self
      def unlisted(root, ids)
        oldest = Process.clock_gettime(Process::CLOCK_MONOTONIC) - UNLISTED_LIFETIME
        @unlisted_lock.synchronize do
          known = @unlisted[root.to_s] || {}
          known.select! { |id, (_, read_at)| ids.include?(id) && read_at > oldest }
          known.transform_values(&:first)
        end
      end

      def keep_unlisted(root, records)
        now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        @unlisted_lock.synchronize { (@unlisted[root.to_s] ||= {}).merge!(records.transform_values { |batch| [batch, now] }) }
      end
    end

    attr_reader :root
    # How many records the last listing had no time to read.
    attr_reader :unread
    attr_writer :lock_seconds

    def initialize(libraries, root: ENV.fetch("DUPLICATE_ADJUDICATOR_BACKUP_ROOT", DEFAULT_ROOT))
      configured = Pathname.new(root)
      unless configured.absolute? && configured == configured.cleanpath && configured != configured.parent
        raise Error, "Configure an absolute, normalized restore folder inside the bind mount."
      end

      @mount = configured.parent.realpath
      @root = @mount.join(configured.basename)
      libraries.select { |library| library.storage_service == "filesystem" }.each do |library|
        next if library.path.to_s.empty?

        path = Pathname.new(library.path).expand_path
        library_root = path.exist? ? path.realpath : path
        if inside?(@root, library_root) || inside?(library_root, @root)
          raise Error, "The restore folder must be outside all Manyfold libraries."
        end
      end
      safe_directory(@root) if @root.exist? || @root.symlink?
    rescue SystemCallError, ArgumentError
      raise Error, "Manyfold cannot access the configured restore folder’s parent inside the container."
    end

    # Pass pair to show a plan for one of many copies. The restore folder is then checked once for all of them.
    def plan(left, right, pair: nil)
      restore = pair ? (@shown_restore_folder ||= restore_folder) : restore_folder
      pair ||= StoragePreview.call(left, right)
      unless pair.status == :possible
        raise Error, StoragePreview::ISSUES.fetch(pair.status, "Both records already share the same stored file.")
      end

      paths = [pair.source_path, pair.target_path]
      unless paths.all? { |path| inside?(path, @mount) && !inside?(path, @root) }
        raise Error, "Both copies must be inside the restore folder’s parent bind mount."
      end

      unless restore[:writable] && pair.target_path.dirname.writable? && restore[:device] == pair.target.dev
        raise Error, "The restore folder and duplicate’s directory must be writable on the same filesystem."
      end

      source, target = paths.map { |path| path.relative_path_from(@mount).to_s }
      fingerprint = Digest::SHA256.hexdigest(JSON.generate(
        [@root.to_s, source, target, stamp(pair.source), stamp(pair.target)]
      ))
      batch_fingerprint = Digest::SHA256.hexdigest(JSON.generate(
        [@root.to_s, source, target, content_stamp(pair.source), stamp(pair.target)]
      ))
      Plan.new(pair: pair, source: source, target: target, fingerprint: fingerprint, batch_fingerprint: batch_fingerprint)
    rescue SystemCallError, ArgumentError
      raise Error, "The files or restore folder could not be checked."
    end

    def apply(left, right, digest:, fingerprint:, warnings:, batch_member: false)
      batch = nil
      backup_saved = false
      with_lock do
        checked = plan(left, right)
        expected = batch_member ? checked.batch_fingerprint : checked.fingerprint
        unless expected == fingerprint
          raise Error, "The files changed after the preview. Review the hard-link plan again."
        end

        pair = checked.pair
        batch_member ? verify_keeper!(pair.source_path, digest, pair.source) : verify!(pair.source_path, digest, pair.source)
        verify_known!(pair.target_path, digest, pair.target)

        id = SecureRandom.uuid
        batch = {
          "id" => id, "state" => "pending", "created_at" => Time.now.utc.iso8601,
          "digest" => digest, "source" => checked.source, "target" => checked.target,
          "target_file" => right.public_id, "allocation_bytes" => pair.bytes,
          "keeper_inode" => identity(pair.source), "original_inode" => identity(pair.target),
          "warnings" => warnings
        }
        batch_directory = @root.join(id)
        make_directory(batch_directory, sync: false)
        begin
          write_manifest(batch, index: false, sync: false)
          backup = backup_path(batch)
          folders = make_backup_directories(batch_directory, backup.dirname)
          assert_unchanged!(pair.target_path, pair.target, links: 1)
          File.link(pair.target_path, backup)
          backup_saved = true
          # Everything about the saved original must be on disk before the copy is replaced.
          sync_together([@root, batch_directory, batch_directory.join("manifest.json"), *folders])
          assert_unchanged!(backup, pair.target)

          replace_with_link(pair.source_path, pair.target_path, linking: pair.source, replacing: pair.target)
          assert_unchanged!(backup, pair.target)
          write_manifest(batch.merge("state" => "linked"))
        rescue Error, SystemCallError
          # If the copy was not replaced, the record holds nothing that is not still in the library.
          backup_saved = false if discard_record(batch)
          raise
        end
        id
      end
    rescue Error, SystemCallError => error
      raise if error.is_a?(Error) && !backup_saved

      message = case error
      when Error then error.message
      when Errno::EXDEV then "The paths cross mount boundaries. Check the Manyfold bind mount."
      when Errno::EPERM, Errno::EACCES, Errno::EROFS
        "The filesystem denied the operation (#{error.class.name}). Check mount options, file ownership, and directory permissions."
      when Errno::ENOSPC, Errno::EDQUOT then "The filesystem is out of space or has reached its quota."
      else "The filesystem could not finish the operation (#{error.class.name})."
      end

      linked = backup_saved && state(batch) == "linked"
      raise Error.new(message, backup_id: backup_saved ? batch.fetch("id") : nil, linked: linked)
    end

    def apply_batch_member(left, right, digest:, fingerprint:, warnings:)
      apply(left, right, digest: digest, fingerprint: fingerprint, warnings: warnings, batch_member: true)
    end

    # Updates the index once for every record written in the block. Writing it after each one takes longer
    # the more records there are.
    def index_together
      return yield if @unindexed

      begin
        @unindexed = {}
        yield
      ensure
        added = @unindexed
        @unindexed = nil
        remember(added, [], wait: @lock_seconds || LOCK_SECONDS) if added.any?
      end
    end

    # Reads and hashes files side by side while the block links them one at a time. A file counts as verified
    # only if its inode, size, and modification time are still the same when it is linked.
    def verify_ahead(files, threads: 4)
      return yield if @ahead

      waiting = Queue.new
      @ahead = {}
      files.each do |file|
        path = StoragePreview.indexed_path(file)
        stat = path && regular_stat(path)
        next unless stat

        key = [path, file.digest, content_stamp(stat)]
        next if @ahead.key?(key)

        @ahead[key] = Queue.new
        waiting << [path, file.digest, stat, @ahead[key]]
      rescue SystemCallError, ArgumentError
        next
      end
      waiting.close
      workers = Array.new([threads, waiting.size].min) do
        Thread.new do
          while (path, digest, stat, result = waiting.pop)
            result << hashes_match?(path, digest, stat)
          end
        end
      end
      yield
    ensure
      if workers
        waiting.clear
        workers.each(&:join)
        @ahead = nil
      end
    end

    def independent_plan(left, right)
      source = StoragePreview.indexed_path(left)
      target = StoragePreview.indexed_path(right)
      unless source && target && source != target && inside?(target, @mount) && target.dirname.writable?
        raise Error, "Choose one of two linked copies at distinct, writable filesystem paths."
      end

      original = target.lstat
      unless original.file? && original.nlink > 1 && original.size == right.size && identity(source.lstat) == identity(original)
        raise Error, "The selected paths must still refer to the same stored file."
      end

      fingerprint = Digest::SHA256.hexdigest(JSON.generate([source.to_s, target.to_s, stamp(original)]))
      IndependentPlan.new(source: source, target: target, fingerprint: fingerprint, stat: original)
    rescue SystemCallError, ArgumentError
      raise Error, "The stored paths could not be checked."
    end

    def make_independent(left, right, digest:, fingerprint:)
      with_lock do
        plan = independent_plan(left, right)
        raise Error, "The linked file changed. Preview the independent copy again." unless plan.fingerprint == fingerprint

        original = plan.stat
        verify!(plan.target, digest, original)
        batches_to_update = batches.select do |batch|
          batch["target_file"] == right.public_id && batch["digest"] == digest && state(batch) == "linked"
        end
        replacement = write_independent_copy(plan, digest)
        batches_to_update.each do |batch|
          write_manifest(batch.merge("state" => "detached", "keeper_inode" => identity(replacement)))
        end
      end
    rescue SystemCallError
      raise Error, "The copy operation could not finish. Check the current file and Saved originals before retrying."
    end

    # Restore records, newest first, as last written. Use state for what is on disk now.
    # With seconds, records missing from the index are read for that long. See unread for how many are left.
    def batches(seconds: nil)
      @unread = 0
      return [] unless @root.exist?

      safe_directory(@root)
      ids = Dir.children(@root).select { |name| ID.match?(name) }
      indexed = read_index
      missing = ids.reject { |id| indexed.key?(id) }
      read = self.class.unlisted(@root, missing.to_set)
      unread = missing.reject { |id| read.key?(id) }
      fresh = side_by_side(unread, seconds: seconds) { |id| listed_batch(id) }
      self.class.keep_unlisted(@root, fresh)
      @unread = unread.size - fresh.size
      added = read.merge(fresh).compact
      found = indexed.slice(*ids).merge(added)
      removed = indexed.keys - ids
      remember(added, removed) if added.any? || removed.any?
      found.values.sort_by { |batch| [batch["created_at"], batch["id"]] }.reverse
    rescue SystemCallError
      raise Error, "Manyfold could not list the restore folder."
    end

    # What is on disk now for several records, by id.
    def states(batches)
      side_by_side(batches) { |batch| state(batch) }.transform_keys { |batch| batch.fetch("id") }
    end

    # Space recorded when each waiting original was linked. Purging can release up to this much.
    def pending_bytes(batches)
      batches.sum { |batch| %w[linked detached].include?(batch["state"]) ? batch["allocation_bytes"].to_i : 0 }
    end

    # Allocated space that purging this saved original can release.
    def reclaimable_bytes(batch)
      return 0 if %w[restored purged].include?(batch["state"])

      saved = regular_stat(backup_path(batch))
      return 0 unless saved && saved.nlink == 1 && same_file?(saved, batch["original_inode"])

      saved.blocks.to_i * 512
    rescue SystemCallError
      0
    end

    def read(id)
      return unless id.is_a?(String) && ID.match?(id)

      directory = @root.join(id)
      return unless directory.exist?

      safe_directory(@root)
      safe_directory(directory)
      batch = read_manifest(directory)
      raise Error, "This restore record is invalid." unless valid_batch?(batch, id)

      batch
    rescue Errno::ENOENT
      nil
    rescue SystemCallError, JSON::ParserError, TypeError
      raise Error, "This restore record could not be read."
    end

    def state(batch)
      return batch.fetch("state") if %w[restored purged].include?(batch.fetch("state"))

      live_stat = regular_stat(@mount.join(batch.fetch("target")))
      saved_stat = regular_stat(backup_path(batch))
      saved = !saved_stat.nil?
      live_original = same_file?(live_stat, batch["original_inode"])
      live_keeper = same_file?(live_stat, batch["keeper_inode"])
      saved_original = same_file?(saved_stat, batch["original_inode"])
      # Linking stopped partway. Versions before 0.15.2 left these records behind.
      if batch["state"] == "pending"
        return "no_backup" unless saved
        return "not_replaced" if live_original && saved_original
      end
      return (batch["state"] == "detached") ? "detached" : "linked" if live_keeper && saved_original
      return "original_in_place" if live_original && saved_original
      return "restored" if live_original && !saved && %w[linked detached].include?(batch["state"])
      return "purged" if live_keeper && !saved && %w[linked detached].include?(batch["state"])
      return "original_in_place" if live_original && !saved

      "attention"
    rescue SystemCallError
      "attention"
    end

    def finish(id, file, action)
      with_lock(create: false) do
        batch = read(id)
        raise Error, "This restore record is unavailable." unless batch

        state = state(batch)
        if (action == :restore && state == "restored") || (action == :purge && state == "purged")
          # An earlier attempt may have stopped before it saved this.
          (batch["state"] == state) ? index_manifest(batch) : write_manifest(batch.merge("state" => state))
          return batch
        end

        original_in_place = %w[original_in_place not_replaced].include?(state)
        can_finish = %w[linked detached].include?(state) || (action == :restore && original_in_place)
        unless can_finish
          raise Error, "The paths changed after the operation. The backup was left in place."
        end

        live = @mount.join(batch.fetch("target"))
        unless file && file.public_id == batch.fetch("target_file") && StoragePreview.indexed_path(file) == live
          raise Error, "The Manyfold file no longer points to the recorded path. Restore the backup manually."
        end

        backup = backup_path(batch)
        digest = batch.fetch("digest")
        live_identity = original_in_place ? batch["original_inode"] : batch["keeper_inode"]
        current = verify_current!(live, digest, live_identity)
        saved = verify_current!(backup, digest, batch["original_inode"]) if !original_in_place || backup.exist?
        if action == :restore && !original_in_place
          replace_with_link(backup, live, linking: saved, replacing: current)
        end

        if saved
          unless same_file?(regular_stat(backup), batch["original_inode"])
            raise Error, "The saved file changed. The backup was left in place."
          end

          if action == :purge
            assert_unchanged!(live, current)
            assert_unchanged!(backup, saved)
          end
          File.unlink(backup)
          sync_directory(backup.dirname)
        end
        finished = batch.merge("state" => (action == :restore) ? "restored" : "purged")
        write_manifest(finished)
        finished
      end
    rescue SystemCallError
      raise Error, "The operation could not finish. Reload Saved originals to see its current state."
    end

    # Remove a record where linking stopped before the copy was replaced. Any saved original
    # is another link to the file still in the library, so removing it loses nothing.
    def clear(id)
      with_lock(create: false) do
        batch = read(id)
        raise Error, "This restore record is unavailable." unless batch
        unless %w[no_backup not_replaced].include?(state(batch))
          raise Error, "This record holds a saved original that differs from the library file, or linking finished. Open it to restore or purge instead."
        end

        remove_unreplaced(batch)
      end
    end

    # What is on disk now for a record, compared with what it recorded. Reads file metadata only.
    def inspect_record(batch)
      live = plain_stat(@mount.join(batch.fetch("target")))
      saved = plain_stat(backup_path(batch))
      role = lambda do |stat|
        next "missing" unless stat
        next "not_file" unless stat.file?

        if same_file?(stat, batch["original_inode"]) then "original"
        elsif same_file?(stat, batch["keeper_inode"]) then "keeper"
        else "other"
        end
      end
      facts = ->(stat) { stat && {"inode" => identity(stat), "links" => stat.nlink, "bytes" => stat.size} }
      {"library" => role.call(live), "saved" => role.call(saved),
       "same_file" => !!(live && saved && identity(live) == identity(saved)),
       "same_size" => !!(live && saved && live.size == saved.size),
       "library_file" => facts.call(live), "saved_file" => facts.call(saved),
       "recorded" => {"original" => batch["original_inode"], "keeper" => batch["keeper_inode"]}}
    end

    # Record linking that finished when its last update was lost, for up to the given seconds.
    # Returns the ids it updated. Skipped if another operation is running.
    def settle(batches, seconds: 10)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
      settled = {}
      # Look for finished links first, so the lock is not held while checking records that cannot be settled.
      # In a random order, so those do not use up the time on every visit.
      found = side_by_side(batches.shuffle, seconds: seconds) { |batch| state(batch) }.select { |_, now| now == "linked" }.keys
      return [] if found.empty?

      with_lock(create: false, wait: 0) do
        found.each do |listed|
          break if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

          batch = read(listed.fetch("id"))
          next unless batch && batch["state"] == "pending" && state(batch) == "linked"

          settled[batch.fetch("id")] = batch.merge("state" => "linked")
          write_manifest(settled[batch.fetch("id")], index: false)
        end
      ensure
        write_index(read_index.merge(settled)) if settled.any?
      end
      settled.keys
    rescue Error, SystemCallError
      settled&.keys || []
    end

    private

    # The block's result for each item, by item. Items not started in time are left out.
    def side_by_side(items, seconds: nil)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds if seconds
      waiting = Queue.new(items).close
      workers = Array.new([READERS, items.size].min) do
        Thread.new do
          Thread.current.report_on_exception = false
          done = {}
          until deadline && Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
            item = waiting.pop or break
            done[item] = yield(item)
          end
          done
        end
      end
      workers.map(&:value).reduce({}, :merge)
    end

    def restore_folder
      directory = @root.exist? ? safe_directory(@root) : @mount
      {writable: directory.writable?, device: directory.stat.dev}
    end

    def remove_record(id)
      directory = safe_directory(@root.join(id))
      files, folders = [], []
      Find.find(directory.to_s) do |entry|
        path = Pathname.new(entry)
        stat = path.lstat
        if stat.directory?
          folders << path
        elsif stat.file? && path.dirname == directory && (path.basename.to_s == "manifest.json" || path.basename.to_s.start_with?(".manifest-"))
          files << path
        else
          raise Error, "The record folder holds other files. It was left in place."
        end
      end
      files.each { |path| File.unlink(path) }
      folders.reverse_each { |path| Dir.rmdir(path) }
      sync_directory(@root)
      index = read_index
      write_index(index.except(id)) if index.key?(id)
    end

    # Callers hold the lock.
    def remove_unreplaced(batch)
      backup = backup_path(batch)
      if backup.exist? || backup.symlink?
        unless state(batch) == "not_replaced"
          raise Error, "The saved original differs from the library file. It was left in place."
        end

        File.unlink(backup)
      end
      remove_record(batch.fetch("id"))
    end

    def discard_record(batch)
      remove_unreplaced(batch)
      true
    rescue Error, SystemCallError
      false
    end

    def plain_stat(path)
      path.lstat
    rescue Errno::ENOENT, Errno::ENOTDIR, Errno::ELOOP
      nil
    end

    def read_manifest(directory)
      JSON.parse(File.open(directory.join("manifest.json"), READ_FILE) { |file| file.read(65_537) })
    end

    def valid_batch?(batch, id)
      batch.is_a?(Hash) && batch["id"] == id && batch["created_at"].is_a?(String) &&
        batch["digest"].is_a?(String) && Index::SHA512.match?(batch["digest"]) &&
        valid_relative?(batch["target"]) && valid_relative?(batch["source"]) &&
        batch["target_file"].is_a?(String) && valid_inode?(batch["keeper_inode"]) &&
        valid_inode?(batch["original_inode"]) && batch["warnings"].is_a?(Array) &&
        batch["warnings"].all? { |warning| warning.is_a?(Integer) } &&
        %w[pending linked detached restored purged].include?(batch["state"]) &&
        (batch["allocation_bytes"].nil? || batch["allocation_bytes"].is_a?(Integer))
    end

    # A record missing from the index. The caller has already checked the restore folder.
    def listed_batch(id)
      directory = @root.join(id)
      return unless directory.lstat.directory?

      batch = read_manifest(directory)
      batch if valid_batch?(batch, id)
    rescue SystemCallError, JSON::ParserError, TypeError
      nil
    end

    # Unreadable or invalid entries are left out, so batches reads those records again.
    def read_index
      index = JSON.parse(File.open(@root.join(INDEX), READ_FILE, &:read))
      return {} unless index.is_a?(Hash) && index["version"] == 1 && index["batches"].is_a?(Hash)

      index["batches"].select { |id, batch| ID.match?(id) && valid_batch?(batch, id) }
    rescue SystemCallError, JSON::ParserError, TypeError
      {}
    end

    # How far a record has come. An entry in the index is only replaced by a later state.
    PROGRESS = {nil => 0, "pending" => 1, "linked" => 2, "detached" => 2, "restored" => 3, "purged" => 3}.freeze

    # Add or update records. A record written meanwhile keeps its newer entry.
    def remember(added, removed, wait: 0)
      with_lock(create: false, wait: wait) do
        removed = removed.reject { |id| @root.join(id).exist? }
        index = read_index
        added.each { |id, batch| index[id] = batch if PROGRESS[batch["state"]] > PROGRESS[index.dig(id, "state")] }
        write_index(index.except(*removed))
      end
    rescue Error, SystemCallError
      # Another operation holds the lock. A later listing adds these records.
      nil
    end

    # Callers hold the lock.
    def write_index(entries)
      temporary = @root.join(".index-#{SecureRandom.uuid}")
      File.open(temporary, File::WRONLY | File::CREAT | File::EXCL | File::NOFOLLOW, 0o600) do |file|
        file.write(JSON.generate({"version" => 1, "batches" => entries}))
      end
      File.rename(temporary, @root.join(INDEX))
    ensure
      File.unlink(temporary) if temporary&.exist?
    end

    def index_manifest(batch)
      return @unindexed[batch.fetch("id")] = batch if @unindexed

      write_index(read_index.merge(batch.fetch("id") => batch))
    rescue SystemCallError
      # Without the index, the next listing reads every record again.
      begin
        File.unlink(@root.join(INDEX))
      rescue SystemCallError
        nil
      end
    end

    def write_independent_copy(plan, digest)
      stage = plan.target.dirname.join(".duplicate-adjudicator-#{SecureRandom.uuid}")
      File.open(stage, File::WRONLY | File::CREAT | File::EXCL | File::NOFOLLOW, 0o600) do |output|
        File.open(plan.target, READ_FILE) do |input|
          unless stamp(input.stat) == stamp(plan.stat)
            raise Error, "The linked file changed while it was being copied."
          end
          IO.copy_stream(input, output)
        end
        original = plan.stat
        output.chown(original.uid, original.gid) if output.stat.uid != original.uid || output.stat.gid != original.gid
        output.chmod(original.mode & 0o7777)
      end
      File.utime(plan.stat.atime, plan.stat.mtime, stage)
      staged = stage.lstat
      verify!(stage, digest, staged)
      assert_unchanged!(plan.target, plan.stat)
      assert_unchanged!(plan.source, plan.stat)
      File.rename(stage, plan.target)
      sync_directory(plan.target.dirname)
      assert_unchanged!(plan.target, staged)
      staged
    ensure
      File.unlink(stage) if stage&.exist?
    end

    def with_lock(create: true, wait: @lock_seconds || LOCK_SECONDS)
      make_directory(@root) if create && !@root.exist?
      safe_directory(@root)
      File.open(@root.join(".adjudicator.lock"), File::RDWR | File::CREAT | File::NOFOLLOW, 0o600) do |lock|
        unless lock.stat.file? && acquired?(lock, wait)
          raise Error, "Another disk operation is running. Try again after it finishes."
        end

        yield
      end
    end

    def acquired?(lock, seconds)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
      until lock.flock(File::LOCK_EX | File::LOCK_NB)
        return false if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

        sleep 0.05
      end
      true
    end

    def replace_with_link(source, target, linking:, replacing:)
      stage = target.dirname.join(".duplicate-adjudicator-#{SecureRandom.uuid}")
      assert_unchanged!(source, linking)
      File.link(source, stage)
      assert_unchanged!(stage, linking)
      assert_unchanged!(source, linking)
      assert_unchanged!(target, replacing)
      File.rename(stage, target)
      sync_directory(target.dirname)
      assert_unchanged!(source, linking)
      assert_unchanged!(target, linking)
    ensure
      if stage && identity(regular_stat(stage)) == identity(linking)
        File.unlink(stage)
      end
    end

    def verify_current!(path, digest, expected_inode)
      stat = regular_stat(path)
      unless same_file?(stat, expected_inode)
        raise Error, "The stored file changed. The backup was left in place."
      end

      verify!(path, digest, stat)
      stat
    end

    # Hash a batch's keeper once. Later copies only need its inode and content metadata to be unchanged.
    def verify_keeper!(path, digest, stat)
      verified = [path, digest, content_stamp(stat)]
      return assert_unchanged!(path, stat) if @verified_keeper == verified

      verify_known!(path, digest, stat)
      @verified_keeper = verified
    end

    # Uses the result of verify_ahead. A file that failed there is checked again, which reports why.
    def verify_known!(path, digest, stat)
      result = @ahead&.delete([path, digest, content_stamp(stat)])
      result&.pop ? assert_unchanged!(path, stat) : verify!(path, digest, stat)
    end

    def hashes_match?(path, digest, stat)
      verify!(path, digest, stat)
      true
    rescue
      false
    end

    def verify!(path, digest, expected)
      hash = Digest::SHA512.new
      file_stamp = content_stamp(expected)
      File.open(path, READ_FILE) do |file|
        opened = file.stat
        unless opened.file? && content_stamp(opened) == file_stamp
          raise Error, "The stored file or its attributes changed before verification (#{path.relative_path_from(@mount)}). Review the hard-link plan again."
        end

        while (chunk = file.read(1024 * 1024))
          hash.update(chunk)
        end
        unless content_stamp(file.stat) == file_stamp && hash.hexdigest == digest
          raise Error, "The stored bytes or attributes differ from the indexed copy (#{path.relative_path_from(@mount)}). Rescan before linking."
        end
        file.fsync
      end
      assert_unchanged!(path, expected)
    end

    # A hard link changes ctime and nlink. Verify the inode and content metadata
    # across our own link and rename operations even when those fields lag.
    def assert_unchanged!(path, expected, links: nil)
      current = regular_stat(path)
      unless current && content_stamp(current) == content_stamp(expected)
        raise Error, "The stored path or file attributes changed (#{path.relative_path_from(@mount)}). Check Saved originals before retrying."
      end
      if links && current.nlink != links
        raise Error, "The original has another hard link (#{path.relative_path_from(@mount)}). Review the hard-link plan again."
      end
    end

    def stamp(stat)
      [content_stamp(stat), stat.ctime.to_r.to_s, stat.nlink]
    end

    def content_stamp(stat)
      [identity(stat), stat.size, stat.mtime.to_r.to_s, stat.mode, stat.uid, stat.gid]
    end

    # Whether stat is the file recorded as [device, inode]. A network or FUSE share can get a new
    # device number each time it is mounted while its inode numbers stay the same. ManyDupes only
    # links files on one share, so a changed device number is accepted for files on that share now.
    def same_file?(stat, recorded)
      return false unless stat && recorded

      current = identity(stat)
      current == recorded || (current[1] == recorded[1] && current[0] == share_device)
    end

    def share_device
      @share_device ||= @mount.stat.dev
    end

    def identity(stat)
      [stat.dev, stat.ino] if stat
    end

    def regular_stat(path)
      return unless path.realpath == path

      stat = path.lstat
      stat if stat.file?
    rescue Errno::ENOENT, Errno::ELOOP, Errno::ENOTDIR
      nil
    end

    def make_backup_directories(batch_directory, destination)
      directory = batch_directory
      destination.relative_path_from(batch_directory).each_filename.map do |part|
        directory = directory.join(part)
        make_directory(directory, sync: false)
        directory
      end
    end

    def make_directory(path, sync: true)
      Dir.mkdir(path, 0o700)
      sync_directory(path.dirname) if sync
    rescue Errno::EEXIST
      safe_directory(path)
    end

    def safe_directory(path)
      unless path.realpath == path && path.directory?
        raise Error, "The restore directory contains a symbolic link or is unavailable."
      end

      path
    end

    def sync_directory(path)
      File.open(path, File::RDONLY, &:fsync)
    end

    # Each of these waits for the disk, which takes much longer on a network share.
    def sync_together(paths)
      paths.map do |path|
        Thread.new { sync_directory(path) }.tap { |thread| thread.report_on_exception = false }
      end.each(&:join)
    end

    def backup_path(batch)
      @root.join(batch.fetch("id"), "files", batch.fetch("target"))
    end

    def write_manifest(batch, index: true, sync: true)
      directory = safe_directory(@root.join(batch.fetch("id")))
      temporary = directory.join(".manifest-#{SecureRandom.uuid}")
      File.open(temporary, File::WRONLY | File::CREAT | File::EXCL | File::NOFOLLOW, 0o600) do |file|
        file.write(JSON.generate(batch))
        file.flush
        file.fsync if sync
      end
      File.rename(temporary, directory.join("manifest.json"))
      sync_directory(directory) if sync
      index_manifest(batch) if index
    ensure
      File.unlink(temporary) if temporary&.exist?
    end

    def valid_inode?(value)
      value.is_a?(Array) && value.size == 2 && value.all? { |item| item.is_a?(Integer) }
    end

    def valid_relative?(value)
      return false unless value.is_a?(String) && !value.empty? && !value.include?("\0")

      value.split("/", -1).none? { |part| ["", ".", ".."].include?(part) }
    end

    def inside?(path, directory)
      path == directory || path.to_s.start_with?("#{directory.to_s.chomp("/")}/")
    end
  end
end
