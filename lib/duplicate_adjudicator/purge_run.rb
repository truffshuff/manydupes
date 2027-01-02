# frozen_string_literal: true

module DuplicateAdjudicator
  # The saved originals chosen to purge, or the records to clear, and how far that has come.
  class PurgeRun < LinkRun
    FOLDER = ".purges"
    KEY = "id"
    RESULTS_PER_REQUEST = 500

    def self.start(folder, ids:, clear:)
      create(folder, {"clear" => clear, "records" => ids.map { |id| {"id" => id} }})
    end

    def clearing? = plan["clear"]

    def items = plan["records"]

    def status(from: 0)
      progress(from).merge("clear" => clearing?, "records" => items.size)
    end
  end
end
