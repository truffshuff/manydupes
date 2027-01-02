# frozen_string_literal: true

module DuplicateAdjudicator
  # Purges saved originals, or clears records, in Manyfold's background worker. If the worker restarts, it
  # runs this again and the finished records are skipped.
  class PurgeJob < ::ApplicationJob
    queue_as :high

    def perform(user_id, run_id)
      user = ::User.find(user_id)
      return if !user.is_administrator? || ::SiteSettings.demo_mode_enabled?

      run = PurgeRun.find(ReviewStore.default(user.id).folder, run_id)
      run&.work do |records|
        BackupPurger.new(user, run).finish(records)
      rescue StorageOperations::Error => error
        run.finish(error: error.message)
      end
    end
  end
end
