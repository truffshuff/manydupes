# frozen_string_literal: true

require "fileutils"
require "json"
require "pathname"
require "securerandom"
require "time"

module DuplicateAdjudicator
  # The copies chosen from one page plan and how far linking them has come. It is kept in files next to the
  # account's reviews, because the web server and the background worker are separate processes.
  class LinkRun
    ID = /\A[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\z/
    # The worker reports this often. A run that has been silent for longer than QUIET has been interrupted.
    BEAT = 5
    QUIET = 60
    RESULTS_PER_REQUEST = 100

    class << self
      # Returns nil if an earlier run has not ended. Only the latest run is kept.
      def start(folder, groups:, acknowledge:)
        root = folder.join(".links")
        root.mkpath
        File.open(root.join(".lock"), File::RDWR | File::CREAT, 0o600) do |lock|
          lock.flock(File::LOCK_EX)
          earlier = runs(root)
          next if earlier.any? { |run| !run.ended? }

          earlier.each { |run| FileUtils.rm_rf(run.path) }
          run = new(root.join(SecureRandom.uuid))
          run.path.mkdir(0o700)
          run.write("plan.json", {"created_at" => Time.now.utc.iso8601, "acknowledge" => acknowledge, "groups" => groups})
          run
        end
      end

      def find(folder, id)
        return unless id.is_a?(String) && ID.match?(id)

        run = new(folder.join(".links", id))
        run if run.path.join("plan.json").file?
      end

      def latest(folder)
        root = folder.join(".links")
        runs(root).max_by { |run| run.path.mtime } if root.directory?
      end

      private

      def runs(root)
        root.children.select { |path| ID.match?(path.basename.to_s) && path.join("plan.json").file? }.map { |path| new(path) }
      end
    end

    attr_reader :path

    def initialize(path)
      @path = path
      @copies_done = 0
    end

    def id = path.basename.to_s

    def plan = @plan ||= JSON.parse(path.join("plan.json").read)

    def ended? = path.join("end.json").file?

    def seen? = path.join("seen").file?

    def stopping? = ended? || path.join("stop").file?

    def state
      return JSON.parse(path.join("end.json").read)["stopped"] ? "stopped" : "finished" if ended?

      beat = path.join("beat")
      return "waiting" unless beat.file?

      (Time.now - beat.mtime < QUIET) ? "running" : "interrupted"
    rescue Errno::ENOENT
      "waiting"
    end

    def status(from: 0)
      current = state
      all = results
      shown = all.drop(from.clamp(0, all.size)).first(RESULTS_PER_REQUEST)
      more = from + shown.size < all.size
      FileUtils.touch(path.join("seen")) if ended? && !more
      {"run" => id, "state" => current, "groups" => plan["groups"].size, "done" => all.size, "more" => more, "results" => shown,
       "copies" => plan["groups"].sum { |group| group["targets"].size }, "copies_done" => copies_reported,
       "error" => (JSON.parse(path.join("end.json").read)["error"] if ended?)}
    end

    def stop
      FileUtils.touch(path.join("stop"))
      finish unless state == "running"
    end

    def wait_again
      FileUtils.rm_f(path.join("beat"))
    end

    def finish(error: nil)
      write("end.json", {"error" => error, "stopped" => path.join("stop").file?}) unless ended?
    end

    # Yields the groups still to do. Does nothing if another worker has this run or it has ended.
    def work
      path.join(".work").open(File::RDWR | File::CREAT, 0o600) do |lock|
        next if ended? || !lock.flock(File::LOCK_EX | File::LOCK_NB)

        drop_partial_result
        finished = results
        @copies_done = finished.sum { |group| group["copies"].to_i }
        beat
        reporter = Thread.new { loop { sleep(BEAT) && beat } }
        done = finished.map { |group| group["digest"] }.to_set
        yield plan["groups"].reject { |group| done.include?(group["digest"]) }
        finish
      ensure
        if reporter
          reporter.kill.join
          beat
        end
      end
    end

    def add(digest, copies, outcome)
      path.join("results.jsonl").open("a", 0o600) { |file| file.write(JSON.generate(outcome.merge("digest" => digest, "copies" => copies)) + "\n") }
    end

    def copy_finished
      @copies_done += 1
    end

    def write(name, value)
      temporary = path.join(".#{SecureRandom.uuid}")
      File.write(temporary, JSON.generate(value), perm: 0o600)
      File.rename(temporary, path.join(name))
    end

    private

    def beat
      write("beat", @copies_done)
    rescue SystemCallError
      nil
    end

    def copies_reported
      JSON.parse(path.join("beat").read)
    rescue SystemCallError, JSON::ParserError
      0
    end

    def results
      path.join("results.jsonl").each_line.select { |line| line.end_with?("\n") }.map { |line| JSON.parse(line) }
    rescue Errno::ENOENT
      []
    end

    # A worker that was killed can leave half a line.
    def drop_partial_result
      file = path.join("results.jsonl")
      return unless file.file?

      content = file.binread
      file.truncate(content.rindex("\n").to_i + (content.include?("\n") ? 1 : 0)) unless content.end_with?("\n")
    end
  end
end
