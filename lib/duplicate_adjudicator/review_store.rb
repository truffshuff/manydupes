# frozen_string_literal: true

require "json"
require "pathname"
require "securerandom"

module DuplicateAdjudicator
  class ReviewStore
    class Error < StandardError; end

    def initialize(root, account)
      raise Error unless /\A[0-9]+\z/.match?(account.to_s)

      @root = Pathname.new(root).expand_path
      @account = @root.join(account.to_s)
    end

    def read(digest)
      return unless account_ready?

      File.open(record_path(digest), File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |file|
        raise Error unless file.stat.file?

        raw = JSON.parse(file.read(512 * 1024))
        raise Error unless raw.is_a?(Hash) && raw["copies"].is_a?(Array)

        raw
      end
    rescue Errno::ENOENT
      nil
    rescue SystemCallError, JSON::ParserError, TypeError
      raise Error
    end

    # Digests with a saved "later" decision. The list is rebuilt from the reviews if its file is missing or damaged.
    def later
      return [] unless @account.directory?

      read_later || with_lock { read_later || rebuild_later }
    end

    def reviewed_digests
      return [] unless @account.directory?

      checked_directory(@account)
      @account.children.filter_map { |path| path.basename(".json").to_s if path.extname == ".json" }
        .grep(Index::SHA512)
    rescue SystemCallError
      raise Error
    end

    # Pass previous to carry over a review saved with an equivalent older fingerprint.
    def update(digest, fingerprint, previous: nil, import: false)
      with_lock do
        current = read(digest)
        next if import && current

        state = current.merge("fingerprint" => fingerprint) if current && [fingerprint, previous].compact.include?(current["fingerprint"])
        state ||= {"fingerprint" => fingerprint, "copies" => []}
        yield state
        write(record_path(digest), state)
        update_later(digest, state.dig("decision", "type") == "later")
      end
    end

    private

    # The queue reads thousands of reviews in one request, so the folders are checked once.
    def account_ready?
      return true if @account_ready
      return false unless @account.directory?

      checked_directory(@root)
      checked_directory(@account)
      @account_ready = true
    end

    def with_lock
      make_directory(@root)
      make_directory(@account)
      File.open(@account.join(".lock"), File::RDWR | File::CREAT | File::NOFOLLOW, 0o600) do |lock|
        raise Error unless lock.stat.file? && lock.flock(File::LOCK_EX)

        yield
      end
    rescue SystemCallError
      raise Error
    end

    def later_path
      @account.join(".later.json")
    end

    def read_later
      digests = JSON.parse(File.read(later_path))
      digests if digests.is_a?(Array) && digests.all? { |digest| Index::SHA512.match?(digest.to_s) }
    rescue SystemCallError, JSON::ParserError
      nil
    end

    def rebuild_later
      digests = reviewed_digests.select do |digest|
        read(digest)&.dig("decision", "type") == "later"
      rescue Error
        false
      end
      write(later_path, digests)
      digests
    end

    # A missing list stays missing here, so older reviews are still found when it is rebuilt.
    def update_later(digest, later)
      digests = read_later
      return if digests.nil? || digests.include?(digest) == later

      write(later_path, later ? digests + [digest] : digests - [digest])
    end

    def record_path(digest)
      raise Error unless Index::SHA512.match?(digest.to_s)

      @account.join("#{digest}.json")
    end

    def make_directory(path)
      Dir.mkdir(path, 0o700)
      File.open(path.dirname, File::RDONLY, &:fsync)
    rescue Errno::EEXIST
      checked_directory(path)
    end

    def checked_directory(path)
      raise Error unless path.directory? && !path.symlink?
    end

    def write(destination, state)
      temporary = @account.join(".review-#{SecureRandom.uuid}")
      File.open(temporary, File::WRONLY | File::CREAT | File::EXCL, 0o600) do |file|
        file.write(JSON.generate(state))
        file.flush
        file.fsync
      end
      File.rename(temporary, destination)
      File.open(@account, File::RDONLY, &:fsync)
    ensure
      File.unlink(temporary) if temporary&.exist?
    end
  end
end
