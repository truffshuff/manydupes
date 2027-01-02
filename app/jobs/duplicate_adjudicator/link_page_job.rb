# frozen_string_literal: true

module DuplicateAdjudicator
  # Links copies in Manyfold's background worker. If the worker restarts, it runs this again and the
  # finished groups are skipped.
  class LinkPageJob < ::ApplicationJob
    queue_as :high

    def perform(user_id, run_id)
      user = ::User.find(user_id)
      return if !user.is_administrator? || ::SiteSettings.demo_mode_enabled?

      folder = ReviewStore.default(user.id).folder
      run = LinkRun.find(folder, run_id)
      run&.work do |groups|
        PageLinker.new(user, run).link(groups)
      rescue StorageOperations::Error => error
        run.finish(error: error.message)
      end
    end
  end
end
