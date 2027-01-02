# frozen_string_literal: true

module DuplicateAdjudicator
  # Purges or clears the chosen records in the background, with the same checks as doing one at a time.
  class BackupPurger
    include Pundit::Authorization
    include Linking

    # The list of records is written once for this many, because that takes longer the more there are.
    RECORDS_PER_LISTING = 20

    attr_reader :current_user

    def initialize(user, run)
      @current_user = user
      @run = run
      @libraries = policy_scope(::Library).to_a
      storage_operations.lock_seconds = 60
    end

    def finish(records)
      records.each_slice(RECORDS_PER_LISTING) do |slice|
        break if @run.stopping?

        # Results are saved after the list. A worker that stops in between checks these records again.
        results = []
        storage_operations.index_together do
          slice.each do |record|
            break if @run.stopping?

            results << finish_record(record.fetch("id"))
            @run.copy_finished
          end
        end
        results.each { |result| @run.record(result) }
      end
    end

    private

    def finish_record(id)
      batch = storage_operations.read(id)
      # Clearing removes the record, so one that is gone has been cleared.
      return {"id" => id, "bytes" => 0} if batch.nil? && @run.clearing?
      raise StorageOperations::Error, "This restore record is unavailable." unless batch

      if @run.clearing?
        storage_operations.clear(id)
        return {"id" => id, "bytes" => 0}
      end

      bytes = storage_operations.reclaimable_bytes(batch)
      storage_operations.finish(id, backup_file(batch), :purge)
      {"id" => id, "bytes" => bytes}
    rescue StorageOperations::Error => error
      {"id" => id, "name" => batch&.fetch("target"), "error" => error.message}
    rescue ActiveRecord::ActiveRecordError, SystemCallError => error
      Rails.logger.warn("ManyDupes could not finish a saved original (#{error.class})")
      {"id" => id, "name" => batch&.fetch("target"), "error" => "Manyfold could not check this record. Try it again."}
    end
  end
end
